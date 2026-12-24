//! Steganography module for hiding data in images
//!
//! Embeds secret data in the Least Significant Bits (LSB) of image pixels.
//! Supports PNG images with optional AES-256-GCM encryption.
//!
//! Security features:
//! - LSB embedding (1 bit per color channel)
//! - AES-256-GCM encryption of payload
//! - Password-seeded pixel position scrambling
//! - Magic header for detection
//!
//! Capacity: 1 bit per RGB channel = 3 bits per pixel
//! A 256x256 image can hide 256*256*3/8 = 24KB of data

const std = @import("std");
const mem = std.mem;
const crypto = std.crypto;
const Allocator = mem.Allocator;
const flate = std.compress.flate;
const builtin = @import("builtin");

/// Raised when the OS CSPRNG cannot deliver the requested entropy.
pub const RandomError = error{RandomFailure};

/// Cross-platform cryptographic random bytes. SYS_getrandom on Linux
/// (works for both gnu/musl and Android-Bionic without an API-level
/// gate); arc4random on Darwin/BSD; BCryptGenRandom on Windows;
/// /dev/urandom otherwise.
///
/// Returns error.RandomFailure if the buffer could not be fully filled;
/// callers using the output as a nonce/key must not ignore this.
fn fillRandomBytes(buf: []u8) RandomError!void {
    switch (builtin.os.tag) {
        .macos, .ios, .tvos, .watchos, .freebsd, .netbsd, .openbsd, .dragonfly => {
            std.c.arc4random_buf(buf.ptr, buf.len);
        },
        .linux => {
            var filled: usize = 0;
            while (filled < buf.len) {
                const rc = std.os.linux.getrandom(buf.ptr + filled, buf.len - filled, 0);
                if (rc == 0) return error.RandomFailure;
                if (@as(isize, @bitCast(rc)) < 0) return error.RandomFailure;
                filled += rc;
            }
        },
        .windows => if (!@import("win_random.zig").fill(buf)) return error.RandomFailure,
        // WASI has no /dev/urandom; random_get is its CSPRNG. This is what lets the
        // test suite run on wasm32, a genuine 32-bit usize target, under node's WASI.
        .wasi => if (std.os.wasi.random_get(buf.ptr, buf.len) != .SUCCESS) return error.RandomFailure,
        else => {
            const fd = std.c.open("/dev/urandom", .{ .ACCMODE = .RDONLY }, 0);
            if (fd < 0) return error.RandomFailure;
            defer _ = std.c.close(fd);
            var filled: usize = 0;
            while (filled < buf.len) {
                const n = std.c.read(fd, buf.ptr + filled, buf.len - filled);
                if (n <= 0) return error.RandomFailure;
                filled += @intCast(n);
            }
        },
    }
}

/// Magic header to identify steganographic content
const STEGO_MAGIC: [4]u8 = .{ 'Z', 'S', 'S', 'S' };

/// Version for format compatibility
const STEGO_VERSION: u8 = 1;

/// Header structure embedded in image
/// Total: 4 + 1 + 4 + 12 + 16 = 37 bytes minimum
const StegoHeader = struct {
    magic: [4]u8 = STEGO_MAGIC,
    version: u8 = STEGO_VERSION,
    data_len: u32, // Length of encrypted payload
    nonce: [12]u8, // AES-GCM nonce
    tag: [16]u8, // AES-GCM authentication tag
};

pub const HEADER_SIZE = 37;

/// Errors for steganography operations
pub const StegoError = error{
    ImageTooSmall,
    InvalidMagic,
    UnsupportedVersion,
    DecryptionFailed,
    InvalidPng,
    PngDecompressError,
    PngCompressError,
    InvalidPassword,
    CorruptedData,
    /// The IHDR declares more pixels than the decode budget admits (MAX_PIXELS / MAX_DIM).
    ImageTooLarge,
    /// A well-formed PNG this decoder does not handle: bit depth other than 8, Adam7
    /// interlace, a colour type outside 0/2/3/4/6, or (on embed) an indexed carrier,
    /// whose palette encodePng would drop.
    UnsupportedPng,
    /// A chunk CRC or the zlib Adler-32 does not match its data (PNG 1.2 §3.2, RFC 1950).
    PngCrcMismatch,
    /// The image was written by this module, and data for the whole image would
    /// go over what it holds.
    LayerOccupied,
};

/// Derive encryption key from password using HKDF-SHA256
/// Uses only MSBs from pixel salt to ensure consistency (LSBs are modified during embed)
fn deriveKey(password: []const u8, pixel_salt: []const u8) [32]u8 {
    const Kdf = crypto.kdf.hkdf.HkdfSha256;
    // Create MSB-only salt (clear LSBs to ensure same salt for embed/extract)
    var msb_salt: [32]u8 = undefined;
    const salt_len = @min(pixel_salt.len, 32);
    for (msb_salt[0..salt_len], pixel_salt[0..salt_len]) |*msb, pixel| {
        msb.* = pixel & 0xFE; // Clear LSB
    }
    @memset(msb_salt[salt_len..], 0);
    // Extract PRK from password with MSB salt. The PRK keys the expansion, so it is wiped.
    var prk = Kdf.extract(&msb_salt, password);
    defer crypto.secureZero(u8, &prk);
    // Expand to derive key; callers wipe the key they receive.
    var key: [32]u8 = undefined;
    Kdf.expand(&key, "zsss-stego-key", prk);
    return key;
}

/// Generate scrambled pixel positions using password as seed
/// Uses only the MSB (top 7 bits) of pixels for seeding to ensure
/// consistency between embed and extract (since LSBs are modified)
/// When layer_slot is specified (0-255), only uses every 256th pixel starting at that offset
/// to allow multiple non-overlapping layers in the same image
fn generatePixelPositions(
    allocator: Allocator,
    password: []const u8,
    image_pixels: []const u8,
    total_pixels: usize,
    num_positions: usize,
    layer_slot: ?u8,
) ![]usize {
    // Calculate effective pixel count based on layer partitioning
    const effective_pixels = if (layer_slot != null) total_pixels / 256 else total_pixels;
    if (num_positions > effective_pixels) return StegoError.ImageTooSmall;

    // Create seed from password and image MSBs (not LSBs which are modified)
    // Extract MSBs from first 64 pixels for the image seed
    var msb_seed: [64]u8 = undefined;
    const seed_len = @min(image_pixels.len, 64);
    for (msb_seed[0..seed_len], image_pixels[0..seed_len]) |*msb, pixel| {
        msb.* = pixel & 0xFE; // Clear LSB
    }
    @memset(msb_seed[seed_len..], 0);

    var seed_data: [64]u8 = undefined;
    crypto.hash.sha2.Sha256.hash(password, seed_data[0..32], .{});
    crypto.hash.sha2.Sha256.hash(&msb_seed, seed_data[32..64], .{});

    // Initialize positions array
    // If layer_slot is set, only include pixels at indices where (index % 256) == slot
    var positions = try allocator.alloc(usize, effective_pixels);
    errdefer allocator.free(positions);

    if (layer_slot) |slot| {
        // Only use every 256th pixel starting at slot offset
        var pos_idx: usize = 0;
        var pixel_idx: usize = slot;
        while (pixel_idx < total_pixels and pos_idx < effective_pixels) : (pixel_idx += 256) {
            positions[pos_idx] = pixel_idx;
            pos_idx += 1;
        }
    } else {
        // Use all pixels
        for (positions, 0..) |*p, i| p.* = i;
    }

    // Fisher-Yates shuffle using deterministic PRNG
    var prng_state: u64 = 0;
    for (seed_data) |b| {
        prng_state = prng_state *% 31 +% b;
    }

    var i = effective_pixels - 1;
    while (i > 0) : (i -= 1) {
        // Simple LCG PRNG
        prng_state = prng_state *% 6364136223846793005 +% 1442695040888963407;
        const j = @as(usize, @truncate(prng_state)) % (i + 1);
        const tmp = positions[i];
        positions[i] = positions[j];
        positions[j] = tmp;
    }

    // Return only the positions we need
    const result = try allocator.alloc(usize, num_positions);
    @memcpy(result, positions[0..num_positions]);
    allocator.free(positions);

    return result;
}

/// Embed a single bit into a pixel value
inline fn embedBit(pixel: u8, bit: u1) u8 {
    return (pixel & 0xFE) | bit;
}

/// Extract a single bit from a pixel value
inline fn extractBit(pixel: u8) u1 {
    return @truncate(pixel & 1);
}

/// Encrypt data with AES-256-GCM
fn encryptData(
    allocator: Allocator,
    plaintext: []const u8,
    key: [32]u8,
) !struct { ciphertext: []u8, nonce: [12]u8, tag: [16]u8 } {
    var nonce: [12]u8 = undefined;
    try fillRandomBytes(&nonce);

    const ciphertext = try allocator.alloc(u8, plaintext.len);
    var tag: [16]u8 = undefined;

    crypto.aead.aes_gcm.Aes256Gcm.encrypt(
        ciphertext,
        &tag,
        plaintext,
        "",
        nonce,
        key,
    );

    return .{ .ciphertext = ciphertext, .nonce = nonce, .tag = tag };
}

/// Decrypt data with AES-256-GCM
fn decryptData(
    allocator: Allocator,
    ciphertext: []const u8,
    key: [32]u8,
    nonce: [12]u8,
    tag: [16]u8,
) ![]u8 {
    const plaintext = try allocator.alloc(u8, ciphertext.len);
    errdefer {
        crypto.secureZero(u8, plaintext);
        allocator.free(plaintext);
    }

    crypto.aead.aes_gcm.Aes256Gcm.decrypt(
        plaintext,
        ciphertext,
        tag,
        "",
        nonce,
        key,
    ) catch {
        return StegoError.DecryptionFailed;
    };

    return plaintext;
}

/// Embed data into image pixels using LSB with layer partitioning
/// layer_slot: 0-255 assigns this data to a specific layer (uses every 256th pixel starting at slot)
///             null uses all pixels (default behavior)
pub fn embedInPixelsWithLayer(
    allocator: Allocator,
    pixels: []u8,
    data: []const u8,
    password: ?[]const u8,
    layer_slot: ?u8,
) !void {
    // Encrypt if password provided
    var payload: []u8 = undefined;
    var header = StegoHeader{
        .data_len = 0,
        .nonce = undefined,
        .tag = undefined,
    };

    if (password) |pwd| {
        var key = deriveKey(pwd, pixels[0..@min(pixels.len, 64)]);
        defer crypto.secureZero(u8, &key);
        const encrypted = try encryptData(allocator, data, key);
        payload = encrypted.ciphertext;
        header.nonce = encrypted.nonce;
        header.tag = encrypted.tag;
        header.data_len = @intCast(encrypted.ciphertext.len);
    } else {
        payload = try allocator.dupe(u8, data);
        header.data_len = @intCast(data.len);
        @memset(&header.nonce, 0);
        @memset(&header.tag, 0);
    }
    // Without a password the payload is the caller's data in the clear (a share, a secret).
    defer {
        crypto.secureZero(u8, payload);
        allocator.free(payload);
    }

    // Calculate total bits needed (checked: the header stores data_len as a u32)
    if (payload.len > std.math.maxInt(u32)) return StegoError.ImageTooSmall;
    const total_bytes = std.math.add(usize, HEADER_SIZE, payload.len) catch return StegoError.ImageTooSmall;
    const total_bits = std.math.mul(usize, total_bytes, 8) catch return StegoError.ImageTooSmall;

    // Check capacity (3 bits per pixel for RGB)
    // If layer partitioning is active, we only have 1/256th of the pixels available
    const effective_pixels = if (layer_slot != null) pixels.len / 256 else pixels.len;
    const available_bits = (effective_pixels / 3) * 3; // Round down to pixel boundary
    if (total_bits > available_bits) return StegoError.ImageTooSmall;

    // Get scrambled pixel positions if password provided
    var bit_positions: ?[]usize = null;
    defer if (bit_positions) |p| allocator.free(p);

    if (password) |pwd| {
        bit_positions = try generatePixelPositions(
            allocator,
            pwd,
            pixels[0..@min(pixels.len, 256)],
            pixels.len,
            total_bits,
            layer_slot,
        );
    } else if (layer_slot) |slot| {
        // Even without password, need to map to layer-specific positions
        bit_positions = try generatePixelPositions(
            allocator,
            "", // Empty password = no scrambling, just layer partitioning
            pixels[0..@min(pixels.len, 256)],
            pixels.len,
            total_bits,
            slot,
        );
    }

    // Serialize header
    var header_buf: [HEADER_SIZE]u8 = undefined;
    @memcpy(header_buf[0..4], &header.magic);
    header_buf[4] = header.version;
    header_buf[5] = @truncate(header.data_len & 0xFF);
    header_buf[6] = @truncate((header.data_len >> 8) & 0xFF);
    header_buf[7] = @truncate((header.data_len >> 16) & 0xFF);
    header_buf[8] = @truncate((header.data_len >> 24) & 0xFF);
    @memcpy(header_buf[9..21], &header.nonce);
    @memcpy(header_buf[21..37], &header.tag);

    // Combine header and payload
    var full_data = try allocator.alloc(u8, total_bytes);
    defer {
        crypto.secureZero(u8, full_data);
        allocator.free(full_data);
    }
    @memcpy(full_data[0..HEADER_SIZE], &header_buf);
    @memcpy(full_data[HEADER_SIZE..], payload);

    // Embed bits
    var bit_idx: usize = 0;
    for (full_data) |byte| {
        for (0..8) |bit_offset| {
            const bit: u1 = @truncate((byte >> @intCast(7 - bit_offset)) & 1);
            const pixel_idx = if (bit_positions) |pos| pos[bit_idx] else bit_idx;
            pixels[pixel_idx] = embedBit(pixels[pixel_idx], bit);
            bit_idx += 1;
        }
    }
}

/// Embed data into image pixels using LSB (backwards-compatible wrapper)
pub fn embedInPixels(
    allocator: Allocator,
    pixels: []u8,
    data: []const u8,
    password: ?[]const u8,
) !void {
    return embedInPixelsWithLayer(allocator, pixels, data, password, null);
}

/// Extract data from image pixels using LSB with layer partitioning
/// layer_slot: 0-255 extracts from a specific layer
///             null extracts from all pixels (default behavior)
pub fn extractFromPixelsWithLayer(
    allocator: Allocator,
    pixels: []const u8,
    password: ?[]const u8,
    layer_slot: ?u8,
) ![]u8 {
    // First extract header (always at known positions for detection)
    // But if password provided, positions are scrambled
    const header_bits = HEADER_SIZE * 8;

    if (pixels.len < header_bits) return StegoError.ImageTooSmall;

    // Get scrambled positions for header if password provided
    var header_positions: ?[]usize = null;
    defer if (header_positions) |p| allocator.free(p);

    if (password) |pwd| {
        // We need to extract enough to read the header first
        header_positions = try generatePixelPositions(
            allocator,
            pwd,
            pixels[0..@min(pixels.len, 256)],
            pixels.len,
            header_bits,
            layer_slot,
        );
    } else if (layer_slot) |slot| {
        // No password but layer-specific extraction
        header_positions = try generatePixelPositions(
            allocator,
            "", // Empty password = no scrambling, just layer partitioning
            pixels[0..@min(pixels.len, 256)],
            pixels.len,
            header_bits,
            slot,
        );
    }

    // Extract header bytes
    var header_buf: [HEADER_SIZE]u8 = undefined;
    var bit_idx: usize = 0;
    for (&header_buf) |*byte| {
        var b: u8 = 0;
        for (0..8) |_| {
            const pixel_idx = if (header_positions) |pos| pos[bit_idx] else bit_idx;
            const bit = extractBit(pixels[pixel_idx]);
            b = (b << 1) | bit;
            bit_idx += 1;
        }
        byte.* = b;
    }

    // Verify magic
    if (!mem.eql(u8, header_buf[0..4], &STEGO_MAGIC)) {
        return StegoError.InvalidMagic;
    }

    // Check version
    if (header_buf[4] != STEGO_VERSION) {
        return StegoError.UnsupportedVersion;
    }

    // Parse header
    const data_len: u32 = @as(u32, header_buf[5]) |
        (@as(u32, header_buf[6]) << 8) |
        (@as(u32, header_buf[7]) << 16) |
        (@as(u32, header_buf[8]) << 24);
    var nonce: [12]u8 = undefined;
    var tag: [16]u8 = undefined;
    @memcpy(&nonce, header_buf[9..21]);
    @memcpy(&tag, header_buf[21..37]);

    // Now extract the payload. data_len is a u32 read from the pixels: checked
    // arithmetic, so a value near 2^32 is refused on a 32-bit target rather than
    // wrapping to a small bit count that passes the bound below.
    const total_bytes = std.math.add(usize, HEADER_SIZE, data_len) catch return StegoError.CorruptedData;
    const total_bits = std.math.mul(usize, total_bytes, 8) catch return StegoError.CorruptedData;
    if (total_bits > pixels.len) return StegoError.CorruptedData;

    // Get full scrambled positions if password provided
    var payload_positions: ?[]usize = null;
    defer if (payload_positions) |p| allocator.free(p);

    if (password) |pwd| {
        payload_positions = try generatePixelPositions(
            allocator,
            pwd,
            pixels[0..@min(pixels.len, 256)],
            pixels.len,
            total_bits,
            layer_slot,
        );
    } else if (layer_slot) |slot| {
        // No password but layer-specific extraction
        payload_positions = try generatePixelPositions(
            allocator,
            "", // Empty password = no scrambling, just layer partitioning
            pixels[0..@min(pixels.len, 256)],
            pixels.len,
            total_bits,
            slot,
        );
    }

    // Extract payload
    const payload = try allocator.alloc(u8, data_len);
    errdefer {
        crypto.secureZero(u8, payload);
        allocator.free(payload);
    }

    bit_idx = HEADER_SIZE * 8; // Skip header
    for (payload) |*byte| {
        var b: u8 = 0;
        for (0..8) |_| {
            const pixel_idx = if (payload_positions) |pos| pos[bit_idx] else bit_idx;
            const bit = extractBit(pixels[pixel_idx]);
            b = (b << 1) | bit;
            bit_idx += 1;
        }
        byte.* = b;
    }

    // Decrypt if password provided and nonce is non-zero
    var has_encryption = false;
    for (nonce) |b| {
        if (b != 0) {
            has_encryption = true;
            break;
        }
    }

    if (has_encryption) {
        if (password) |pwd| {
            var key = deriveKey(pwd, pixels[0..@min(pixels.len, 64)]);
            defer crypto.secureZero(u8, &key);
            const decrypted = try decryptData(allocator, payload, key, nonce, tag);
            crypto.secureZero(u8, payload);
            allocator.free(payload);
            return decrypted;
        } else {
            return StegoError.InvalidPassword;
        }
    }

    return payload;
}

/// Extract data from image pixels using LSB (backwards-compatible wrapper)
pub fn extractFromPixels(
    allocator: Allocator,
    pixels: []const u8,
    password: ?[]const u8,
) ![]u8 {
    return extractFromPixelsWithLayer(allocator, pixels, password, null);
}

// =============================================================================
// PNG Support
// =============================================================================

const PNG_SIGNATURE: [8]u8 = .{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n' };

/// PNG Image structure
pub const PngImage = struct {
    width: u32,
    height: u32,
    bit_depth: u8,
    color_type: u8,
    pixels: []u8, // Raw RGBA or RGB pixels
    allocator: Allocator,

    pub fn deinit(self: *PngImage) void {
        self.allocator.free(self.pixels);
    }

    /// Get bytes per pixel based on color type
    pub fn bytesPerPixel(self: *const PngImage) usize {
        return bytesPerPixelForColorType(self.color_type);
    }
};

/// Read a 4-byte big-endian unsigned integer
fn readU32BE(data: []const u8) u32 {
    return (@as(u32, data[0]) << 24) |
        (@as(u32, data[1]) << 16) |
        (@as(u32, data[2]) << 8) |
        @as(u32, data[3]);
}

/// Write a 4-byte big-endian unsigned integer
fn writeU32BE(buf: []u8, val: u32) void {
    buf[0] = @truncate((val >> 24) & 0xFF);
    buf[1] = @truncate((val >> 16) & 0xFF);
    buf[2] = @truncate((val >> 8) & 0xFF);
    buf[3] = @truncate(val & 0xFF);
}

/// CRC32 for PNG chunks
fn crc32(data: []const u8) u32 {
    return std.hash.Crc32.hash(data);
}

/// PNG dimensions result
pub const PngDimensions = struct {
    width: usize,
    height: usize,
};

/// Get PNG image dimensions without fully decoding
pub fn getPngDimensions(data: []const u8) !PngDimensions {
    if (data.len < 8 or !mem.eql(u8, data[0..8], &PNG_SIGNATURE)) {
        return StegoError.InvalidPng;
    }

    var pos: usize = 8;
    while (pos + 12 <= data.len) {
        const chunk_len = readU32BE(data[pos..][0..4]);
        const chunk_type = data[pos + 4 ..][0..4];
        // chunk_len is an untrusted big-endian u32; bound it against the bytes that
        // remain after this chunk's length, type and CRC (the loop condition makes
        // `data.len - pos - 12` safe). Never `pos + chunk_len`: on a 32-bit target
        // (the arm/x86 Android archives) that sum wraps and the check passes.
        if (chunk_len > data.len - pos - 12) return StegoError.InvalidPng;
        const chunk_data = data[pos + 8 ..][0..chunk_len];

        if (mem.eql(u8, chunk_type, "IHDR")) {
            if (chunk_len < 8) return StegoError.InvalidPng;
            const width = readU32BE(chunk_data[0..4]);
            const height = readU32BE(chunk_data[4..8]);
            return PngDimensions{
                .width = width,
                .height = height,
            };
        }

        pos += 12 + @as(usize, chunk_len);
    }

    return StegoError.InvalidPng;
}

/// Paeth predictor for PNG filtering
fn paethPredictor(a: i16, b: i16, c: i16) u8 {
    const p = a + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return @intCast(@as(u16, @bitCast(a)) & 0xFF);
    if (pb <= pc) return @intCast(@as(u16, @bitCast(b)) & 0xFF);
    return @intCast(@as(u16, @bitCast(c)) & 0xFF);
}

/// Decode budget for a carrier image.
///
/// Every byte the decoder allocates is derived from the IHDR *before* any IDAT byte is
/// inflated, so a file can cost at most what its header declares, and the header may
/// declare at most this much:
///
///   - `MAX_DIM`    65536 px per side (an IHDR field is a u32; this keeps the size
///                  arithmetic far from overflow on every target);
///   - `MAX_PIXELS` 16,777,216 px (4096 x 4096). The filtered stream is then at most
///                  MAX_PIXELS * 4 (RGBA) + MAX_DIM filter bytes = 67,174,400 bytes, and
///                  the decoder's peak is that stream plus the unfiltered pixels: ~128 MiB,
///                  which a phone survives and a 17 GiB declaration does not.
///
/// Why 16 Mpx: the stego embedder re-encodes the carrier at the same size with STORED
/// deflate blocks (`encodePng`), so an image this library produced is at least as large on
/// disk as its decoded pixels, and the CLI refuses to read a carrier above 100 MiB
/// (`main.zig`, `readFileAlloc`). 16 Mpx x RGBA = 64 MiB is the largest carrier that can
/// come back through that path; EVENT_TICKETS.md's capacity table tops out at 2048 x 2048.
/// A legitimate 4-gigapixel carrier does not exist for this use case; a 65 KB file whose
/// IHDR claims one is a zlib bomb (crypto test campaign 2026-10-11, finding #8 / E-2:
/// 65 KB in, 131 MB peak, with a 17 GiB declaration still admitted).
pub const MAX_DIM: usize = 1 << 16;
pub const MAX_PIXELS: usize = 1 << 24;

/// The IHDR fields the decoder consults (PNG 1.2 §4.1.1).
const PngHeader = struct {
    width: u32,
    height: u32,
    bit_depth: u8,
    color_type: u8,
    compression: u8,
    filter: u8,
    interlace: u8,
};

/// Bytes per pixel for a colour type at bit depth 8.
fn bytesPerPixelForColorType(color_type: u8) usize {
    return switch (color_type) {
        0 => 1, // Grayscale
        2 => 3, // RGB
        3 => 1, // Indexed
        4 => 2, // Grayscale + Alpha
        6 => 4, // RGBA
        else => 3,
    };
}

/// Decode PNG image
pub fn decodePng(allocator: Allocator, data: []const u8) !PngImage {
    if (data.len < 8 or !mem.eql(u8, data[0..8], &PNG_SIGNATURE)) {
        return StegoError.InvalidPng;
    }

    // Pass 1: walk the chunk list without copying anything. Read the IHDR and add up
    // the IDAT lengths, so the budget check below runs before a single IDAT byte is
    // inflated or buffered.
    var header: ?PngHeader = null;
    var idat_total: usize = 0;
    var saw_iend = false;

    var pos: usize = 8;
    while (pos + 12 <= data.len) {
        const chunk_len = readU32BE(data[pos..][0..4]);
        const chunk_type = data[pos + 4 ..][0..4];
        // chunk_len is an untrusted big-endian u32; bound it against the bytes that
        // remain after this chunk's length, type and CRC (the loop condition makes
        // `data.len - pos - 12` safe). Never `pos + chunk_len`: on a 32-bit target
        // (the arm/x86 Android archives) that sum wraps and the check passes.
        if (chunk_len > data.len - pos - 12) return StegoError.InvalidPng;
        const chunk_data = data[pos + 8 ..][0..chunk_len];

        // Every chunk's CRC covers its type and data (PNG 1.2 §3.2). A chunk that fails
        // it is damaged; until 2026-10-11 the field was written and never read (E-5).
        const stored_crc = readU32BE(data[pos + 8 + chunk_len ..][0..4]);
        if (stored_crc != crc32(data[pos + 4 ..][0 .. 4 + chunk_len])) return StegoError.PngCrcMismatch;

        if (mem.eql(u8, chunk_type, "IHDR")) {
            // Exactly one IHDR, first, 13 bytes (PNG 1.2 §4.1.1).
            if (header != null or chunk_len != 13) return StegoError.InvalidPng;
            header = .{
                .width = readU32BE(chunk_data[0..4]),
                .height = readU32BE(chunk_data[4..8]),
                .bit_depth = chunk_data[8],
                .color_type = chunk_data[9],
                .compression = chunk_data[10],
                .filter = chunk_data[11],
                .interlace = chunk_data[12],
            };
        } else if (header == null) {
            return StegoError.InvalidPng;
        } else if (mem.eql(u8, chunk_type, "IDAT")) {
            idat_total = std.math.add(usize, idat_total, chunk_len) catch return StegoError.InvalidPng;
        } else if (mem.eql(u8, chunk_type, "IEND")) {
            saw_iend = true;
            break;
        }

        pos += 12 + @as(usize, chunk_len);
    }

    // A file that ends before IEND is truncated (PNG 1.2 §4.1.4), whatever it holds so far.
    if (!saw_iend) return StegoError.InvalidPng;
    const ihdr = header orelse return StegoError.InvalidPng;
    const width = ihdr.width;
    const height = ihdr.height;

    if (width == 0 or height == 0) return StegoError.InvalidPng;

    // Only compression method 0 and filter method 0 are defined (PNG 1.2 §4.1.1).
    if (ihdr.compression != 0 or ihdr.filter != 0) return StegoError.InvalidPng;
    // This decoder reads 8-bit, non-interlaced samples of the five defined colour types.
    // bit_depth and interlace were read and never consulted until 2026-10-11 (E-5): a
    // 16-bit or Adam7 carrier decoded to garbage and embed re-encoded the garbage under
    // the original bit depth.
    switch (ihdr.color_type) {
        0, 2, 3, 4, 6 => {},
        else => return StegoError.UnsupportedPng,
    }
    if (ihdr.bit_depth != 8) return StegoError.UnsupportedPng;
    if (ihdr.interlace == 1) return StegoError.UnsupportedPng;
    if (ihdr.interlace != 0) return StegoError.InvalidPng;

    // width/height are untrusted IHDR fields (each up to 2^32-1). Reject
    // absurd dimensions up front — before any decompression or allocation —
    // so a crafted IHDR can't integer-overflow the later size math or force
    // an enormous allocation.
    if (width > MAX_DIM or height > MAX_DIM) return StegoError.InvalidPng;
    const pixel_total = std.math.mul(usize, width, height) catch return StegoError.ImageTooLarge;
    if (pixel_total > MAX_PIXELS) return StegoError.ImageTooLarge;

    // The filtered stream the IHDR declares: one filter byte per row plus the pixels.
    // This is the only size the decoder will inflate; it is bounded by MAX_PIXELS above.
    const bpp = bytesPerPixelForColorType(ihdr.color_type);
    const scanline_len = std.math.mul(usize, width, bpp) catch return StegoError.InvalidPng;
    const row_stride = std.math.add(usize, 1, scanline_len) catch return StegoError.InvalidPng;
    const expected_len = std.math.mul(usize, height, row_stride) catch return StegoError.InvalidPng;

    // Pass 2: the IDAT chunks, concatenated into exactly the space they need (no
    // growth doubling), which is at most the input itself.
    const idat = try allocator.alloc(u8, idat_total);
    defer allocator.free(idat);
    {
        var filled: usize = 0;
        pos = 8;
        while (pos + 12 <= data.len) {
            const chunk_len = readU32BE(data[pos..][0..4]);
            const chunk_type = data[pos + 4 ..][0..4];
            if (mem.eql(u8, chunk_type, "IDAT")) {
                @memcpy(idat[filled..][0..chunk_len], data[pos + 8 ..][0..chunk_len]);
                filled += chunk_len;
            } else if (mem.eql(u8, chunk_type, "IEND")) {
                break;
            }
            pos += 12 + @as(usize, chunk_len);
        }
        std.debug.assert(filled == idat_total);
    }

    if (idat.len < 6) return StegoError.PngDecompressError;

    // Check zlib header (CMF, FLG)
    const cmf: u16 = idat[0];
    const flg: u16 = idat[1];
    if ((cmf & 0x0F) != 8) return StegoError.PngDecompressError; // Must be deflate
    if (((cmf * 256 + flg) % 31) != 0) return StegoError.PngDecompressError; // Header checksum

    // Inflate into a buffer of exactly the declared size. A stream that is shorter is
    // truncated or lying; one that has more is refused on the first surplus byte,
    // without inflating the rest. The decompressor's window lives on the stack, so a
    // crafted file costs `idat.len + expected_len` and nothing it chooses.
    var input_reader = std.Io.Reader.fixed(idat);
    var decomp_buffer: [flate.max_window_len]u8 = undefined;
    var decompress_state: flate.Decompress = .init(&input_reader, .zlib, &decomp_buffer);

    const filtered = try allocator.alloc(u8, expected_len);
    defer allocator.free(filtered);

    const got = decompress_state.reader.readSliceShort(filtered) catch return StegoError.PngDecompressError;
    if (got < expected_len) return StegoError.PngDecompressError;
    if (decompress_state.reader.peek(1)) |_| {
        return StegoError.InvalidPng;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return StegoError.PngDecompressError,
    }

    // RFC 1950 §2.2: the trailer is the Adler-32 of the uncompressed data. std's
    // Decompress stores it (EndOfStream above means the trailer was read) and leaves
    // the comparison to the caller; a mismatch is a damaged or forged stream.
    const stored_adler = switch (decompress_state.container_metadata) {
        .zlib => |z| z.adler,
        else => unreachable,
    };
    if (stored_adler != std.hash.Adler32.hash(filtered)) return StegoError.PngCrcMismatch;

    // Allocate pixel buffer
    const pixel_count = std.math.mul(usize, scanline_len, height) catch return StegoError.InvalidPng;
    const pixels = try allocator.alloc(u8, pixel_count);
    errdefer allocator.free(pixels);

    // Unfilter scanlines
    var prev_scanline: ?[]const u8 = null;
    var y: usize = 0;
    while (y < height) : (y += 1) {
        const scanline_start = y * row_stride;
        const filter_type = filtered[scanline_start];
        const raw_scanline = filtered[scanline_start + 1 ..][0..scanline_len];
        const pixel_row = pixels[y * scanline_len ..][0..scanline_len];

        for (0..scanline_len) |x| {
            const raw = raw_scanline[x];
            const a: i16 = if (x >= bpp) @as(i16, pixel_row[x - bpp]) else 0;
            const b: i16 = if (prev_scanline) |prev| @as(i16, prev[x]) else 0;
            const c: i16 = if (prev_scanline != null and x >= bpp)
                @as(i16, prev_scanline.?[x - bpp])
            else
                0;

            pixel_row[x] = switch (filter_type) {
                0 => raw, // None
                1 => raw +% @as(u8, @intCast(@as(u16, @bitCast(a)) & 0xFF)), // Sub
                2 => raw +% @as(u8, @intCast(@as(u16, @bitCast(b)) & 0xFF)), // Up
                3 => raw +% @as(u8, @intCast((@as(u16, @bitCast(a)) + @as(u16, @bitCast(b))) / 2)), // Average
                4 => raw +% paethPredictor(a, b, c), // Paeth
                else => return StegoError.InvalidPng, // PNG 1.2 §6.2 defines 0..4 only
            };
        }

        prev_scanline = pixel_row;
    }

    return PngImage{
        .width = width,
        .height = height,
        .bit_depth = ihdr.bit_depth,
        .color_type = ihdr.color_type,
        .pixels = pixels,
        .allocator = allocator,
    };
}

/// ArrayList-backed Writer for compression output
const ArrayListWriter = struct {
    list: *std.ArrayList(u8),
    allocator: Allocator,
    err: ?anyerror = null,

    fn drain(w: *std.Io.Writer, data: []const u8) std.Io.Writer.Error!usize {
        const self: *ArrayListWriter = @alignCast(@fieldParentPtr("writer", w));
        self.list.appendSlice(self.allocator, data) catch |e| {
            self.err = e;
            return error.WriteFailed;
        };
        return data.len;
    }
};

/// Encode PNG image
pub fn encodePng(allocator: Allocator, image: *const PngImage) ![]u8 {
    const bpp = image.bytesPerPixel();
    const scanline_len = image.width * bpp;

    // Create filtered scanlines (using filter type 0 = None for simplicity)
    var filtered: std.ArrayList(u8) = .empty;
    defer filtered.deinit(allocator);

    var y: usize = 0;
    while (y < image.height) : (y += 1) {
        try filtered.append(allocator, 0); // Filter type: None
        const row_start = y * scanline_len;
        try filtered.appendSlice(allocator, image.pixels[row_start..][0..scanline_len]);
    }

    // Compress with zlib using new flate API
    var compressed: std.ArrayList(u8) = .empty;
    defer compressed.deinit(allocator);

    // Use a simple store compression (no compression) for simplicity
    // This avoids the complex Compress API but still produces valid zlib output
    // Format: 2-byte zlib header + stored deflate blocks + 4-byte adler32

    // Zlib header (78 01 = no compression / fastest)
    try compressed.append(allocator, 0x78);
    try compressed.append(allocator, 0x01);

    // Store filtered data as uncompressed deflate blocks
    var data_pos: usize = 0;
    while (data_pos < filtered.items.len) {
        const remaining = filtered.items.len - data_pos;
        const block_size = @min(remaining, 65535);
        const is_final: u8 = if (data_pos + block_size >= filtered.items.len) 1 else 0;

        // Deflate stored block header: BFINAL (1 bit) + BTYPE=00 (2 bits) = 0x00 or 0x01
        try compressed.append(allocator, is_final);

        // LEN (2 bytes little-endian)
        try compressed.append(allocator, @truncate(block_size & 0xFF));
        try compressed.append(allocator, @truncate((block_size >> 8) & 0xFF));

        // NLEN (one's complement of LEN)
        const nlen = ~@as(u16, @intCast(block_size));
        try compressed.append(allocator, @truncate(nlen & 0xFF));
        try compressed.append(allocator, @truncate((nlen >> 8) & 0xFF));

        // Data
        try compressed.appendSlice(allocator, filtered.items[data_pos..][0..block_size]);
        data_pos += block_size;
    }

    // Adler-32 checksum (big-endian)
    const adler = std.hash.Adler32.hash(filtered.items);
    try compressed.append(allocator, @truncate((adler >> 24) & 0xFF));
    try compressed.append(allocator, @truncate((adler >> 16) & 0xFF));
    try compressed.append(allocator, @truncate((adler >> 8) & 0xFF));
    try compressed.append(allocator, @truncate(adler & 0xFF));

    // Build PNG file
    var png: std.ArrayList(u8) = .empty;
    errdefer png.deinit(allocator);

    // Signature
    try png.appendSlice(allocator, &PNG_SIGNATURE);

    // IHDR chunk
    var ihdr: [13]u8 = undefined;
    writeU32BE(ihdr[0..4], image.width);
    writeU32BE(ihdr[4..8], image.height);
    ihdr[8] = image.bit_depth;
    ihdr[9] = image.color_type;
    ihdr[10] = 0; // Compression method
    ihdr[11] = 0; // Filter method
    ihdr[12] = 0; // Interlace method

    try writeChunk(allocator, &png, "IHDR", &ihdr);

    // IDAT chunk(s)
    var idat_pos: usize = 0;
    while (idat_pos < compressed.items.len) {
        const chunk_size = @min(compressed.items.len - idat_pos, 32768);
        try writeChunk(allocator, &png, "IDAT", compressed.items[idat_pos..][0..chunk_size]);
        idat_pos += chunk_size;
    }

    // IEND chunk
    try writeChunk(allocator, &png, "IEND", "");

    return png.toOwnedSlice(allocator);
}

fn writeChunk(allocator: Allocator, output: *std.ArrayList(u8), chunk_type: []const u8, data: []const u8) !void {
    var len_buf: [4]u8 = undefined;
    writeU32BE(&len_buf, @intCast(data.len));
    try output.appendSlice(allocator, &len_buf);
    try output.appendSlice(allocator, chunk_type);
    try output.appendSlice(allocator, data);

    // CRC over type + data
    var crc_data: std.ArrayList(u8) = .empty;
    defer crc_data.deinit(allocator);
    try crc_data.appendSlice(allocator, chunk_type);
    try crc_data.appendSlice(allocator, data);

    var crc_buf: [4]u8 = undefined;
    writeU32BE(&crc_buf, crc32(crc_data.items));
    try output.appendSlice(allocator, &crc_buf);
}

// =============================================================================
// High-level API
// =============================================================================

/// Whether `encodePng` wrote this file, which means that something was hidden in
/// it: no other chunks, the image data in pieces of 32768 bytes, stored without
/// compression, and no row filtered. Another program would have to choose all
/// four. `png_data` is a PNG that `decodePng` accepts, or this says false.
pub fn writtenByZsss(png_data: []const u8) bool {
    var pos: usize = 8;
    var pieces: usize = 0;
    var last_piece: usize = 32768;
    var row: ?usize = null;
    while (pos + 12 <= png_data.len) {
        const chunk_len = readU32BE(png_data[pos..][0..4]);
        if (chunk_len > png_data.len - pos - 12) return false;
        const kind = png_data[pos + 4 ..][0..4];
        const data = png_data[pos + 8 ..][0..chunk_len];
        if (mem.eql(u8, kind, "IHDR") and chunk_len == 13) {
            row = 1 + @as(usize, readU32BE(data[0..4])) *| bytesPerPixelForColorType(data[9]);
        } else if (mem.eql(u8, kind, "IDAT")) {
            if (last_piece != 32768 or chunk_len > 32768) return false;
            // The zlib header, the first stored block's header, the first filter byte.
            if (pieces == 0 and (data.len < 8 or data[0] != 0x78 or data[1] != 0x01 or data[2] > 1 or data[7] != 0)) return false;
            if (pieces == 0) if (row) |r| {
                // Every row that starts in this piece, before the first block ends.
                var at = r;
                while (7 + at < data.len) : (at += r) if (data[7 + at] != 0) return false;
            } else return false;
            pieces += 1;
            last_piece = chunk_len;
        } else if (mem.eql(u8, kind, "IEND")) {
            return pieces > 0 and pos + 12 == png_data.len;
        } else return false;
        pos += 12 + @as(usize, chunk_len);
    }
    return false;
}

/// Embed data into a PNG image with layer partitioning
pub fn embedInPngWithLayer(
    allocator: Allocator,
    png_data: []const u8,
    secret: []const u8,
    password: ?[]const u8,
    layer_slot: ?u8,
) ![]u8 {
    // Decode PNG
    var image = try decodePng(allocator, png_data);
    defer image.deinit();

    // encodePng writes IHDR, IDAT and IEND only. An indexed carrier (colour type 3)
    // needs its PLTE, which would be dropped, and LSB changes to palette indices are
    // visible: refuse it rather than emit an image no viewer can open.
    if (image.color_type == 3) return StegoError.UnsupportedPng;

    if (layer_slot == null and writtenByZsss(png_data)) return StegoError.LayerOccupied;

    // Embed data
    try embedInPixelsWithLayer(allocator, image.pixels, secret, password, layer_slot);

    // Re-encode PNG
    return encodePng(allocator, &image);
}

/// Embed data into a PNG image (backwards-compatible wrapper)
pub fn embedInPng(
    allocator: Allocator,
    png_data: []const u8,
    secret: []const u8,
    password: ?[]const u8,
) ![]u8 {
    return embedInPngWithLayer(allocator, png_data, secret, password, null);
}

/// Extract data from a PNG image with layer partitioning
pub fn extractFromPngWithLayer(
    allocator: Allocator,
    png_data: []const u8,
    password: ?[]const u8,
    layer_slot: ?u8,
) ![]u8 {
    // Decode PNG
    var image = try decodePng(allocator, png_data);
    defer image.deinit();

    // Extract data
    return extractFromPixelsWithLayer(allocator, image.pixels, password, layer_slot);
}

/// Extract data from a PNG image (backwards-compatible wrapper)
pub fn extractFromPng(
    allocator: Allocator,
    png_data: []const u8,
    password: ?[]const u8,
) ![]u8 {
    return extractFromPngWithLayer(allocator, png_data, password, null);
}

// =============================================================================
// Tests
// =============================================================================

test "LSB embed/extract roundtrip" {
    const allocator = std.testing.allocator;

    // Create fake pixel data
    const pixels = try allocator.alloc(u8, 10000);
    defer allocator.free(pixels);
    @memset(pixels, 128);

    const secret = "Hello, Steganography!";

    // Embed without password
    try embedInPixels(allocator, pixels, secret, null);

    // Extract
    const recovered = try extractFromPixels(allocator, pixels, null);
    defer allocator.free(recovered);

    try std.testing.expectEqualStrings(secret, recovered);
}

test "LSB embed/extract with password" {
    const allocator = std.testing.allocator;

    const pixels = try allocator.alloc(u8, 10000);
    defer allocator.free(pixels);
    @memset(pixels, 128);

    const secret = "Secret message with encryption!";
    const password = "correct horse battery staple";

    // Embed with password
    try embedInPixels(allocator, pixels, secret, password);

    // Extract with correct password
    const recovered = try extractFromPixels(allocator, pixels, password);
    defer allocator.free(recovered);

    try std.testing.expectEqualStrings(secret, recovered);
}

test "LSB wrong password fails" {
    const allocator = std.testing.allocator;

    const pixels = try allocator.alloc(u8, 10000);
    defer allocator.free(pixels);
    @memset(pixels, 128);

    const secret = "Secret data";
    const password = "correct password";

    try embedInPixels(allocator, pixels, secret, password);

    // Try to extract with wrong password - wrong password causes different pixel positions,
    // resulting in garbage data that fails magic number check before decryption
    const result = extractFromPixels(allocator, pixels, "wrong password");
    try std.testing.expectError(StegoError.InvalidMagic, result);
}

test "an image this module wrote is recognised, and is not used whole again" {
    const allocator = std.testing.allocator;
    const pixels = try allocator.alloc(u8, 300 * 300 * 4);
    defer allocator.free(pixels);
    @memset(pixels, 200);
    var image: PngImage = .{ .width = 300, .height = 300, .bit_depth = 8, .color_type = 6, .pixels = pixels, .allocator = allocator };
    const ours = try encodePng(allocator, &image);
    defer allocator.free(ours);
    try std.testing.expect(writtenByZsss(ours));
    try std.testing.expectError(StegoError.LayerOccupied, embedInPngWithLayer(allocator, ours, "x", null, null));
    for (0..ours.len) |n| try std.testing.expect(!writtenByZsss(ours[0..n]));
}
