// =============================================================================
// Bitcoin Transaction Builder & Signer
// =============================================================================
// This module provides transaction construction, serialization, and signing
// for P2WPKH (native SegWit) transactions.
//
// Supports:
// - Transaction construction from UTXOs
// - BIP143 sighash computation for SegWit
// - ECDSA signing with secp256k1
// - Witness data generation
//
// Reference:
// - BIP143: https://github.com/bitcoin/bips/blob/master/bip-0143.mediawiki
// - BIP141: https://github.com/bitcoin/bips/blob/master/bip-0141.mediawiki
// =============================================================================

const std = @import("std");
const crypto = std.crypto;
const Sha256 = crypto.hash.sha2.Sha256;
const Secp256k1 = crypto.ecc.Secp256k1;
const bip32 = @import("bip32.zig");
const hash160 = bip32.hash160;

// =============================================================================
// Side-channel mitigations guard
// =============================================================================
//
// Refuse to compile if std.options.side_channels_mitigations is .none.
//
// This module performs ECDSA signing over secp256k1 (signHash, derivePublicKey,
// signTransaction). The underlying Secp256k1.basePoint.mul scalar
// multiplication and the ECDSA signing routine depend on
// std.options.side_channels_mitigations to select between constant-time and
// variable-time implementations. With .none, scalar multiplication branches
// on secret scalar bits — trivially exploitable via timing analysis to
// recover Bitcoin private keys.
//
// This is a Bitcoin transaction signing path. The default (mitigations
// enabled) is correct; this guard catches the case where a downstream build
// accidentally disables them. See gcp_auth/src/rsa.zig:25 for the same
// pattern on an RSA signing path.
comptime {
    if (std.options.side_channels_mitigations == .none) {
        @compileError("bitcoin/tx_builder.zig requires side-channel mitigations enabled. " ++
            "Do not build with side_channels_mitigations = .none — " ++
            "scalar multiplication would leak the private key via timing.");
    }
}

// =============================================================================
// Constants
// =============================================================================

/// SIGHASH types
pub const SIGHASH_ALL: u32 = 0x01;
pub const SIGHASH_NONE: u32 = 0x02;
pub const SIGHASH_SINGLE: u32 = 0x03;
pub const SIGHASH_ANYONECANPAY: u32 = 0x80;

/// Default transaction version
pub const DEFAULT_VERSION: i32 = 2;

/// Default sequence (RBF enabled)
pub const DEFAULT_SEQUENCE: u32 = 0xfffffffd;

/// Maximum sequence (RBF disabled)
pub const MAX_SEQUENCE: u32 = 0xffffffff;

/// Dust limit in satoshis
pub const DUST_LIMIT: u64 = 546;

/// Maximum transaction size (100KB)
pub const MAX_TX_SIZE: usize = 100000;

/// Bytes reserved per output script.
///
/// Sized by the LARGEST script this builder can emit, which is a standards-conformant
/// OP_RETURN: 1 byte OP_RETURN + 2 bytes OP_PUSHDATA1 and its length + 80 bytes of payload
/// = 83. Every other form (P2PKH 25, P2SH 23, P2WPKH 22, P2TR 34) fits well inside it.
pub const OUTPUT_SCRIPT_CAPACITY: usize = 83;

// =============================================================================
// Error Types
// =============================================================================

pub const TxBuilderError = error{
    NoInputs,
    NoOutputs,
    InsufficientFunds,
    InvalidPrivateKey,
    InvalidPublicKey,
    SigningFailed,
    SerializationFailed,
    OutputBelowDust,
    TooManyInputs,
    TooManyOutputs,
    InvalidAddress,
    BufferTooSmall,
    /// hash160 of the signing key's public key is not the input's pubkey_hash, so no
    /// signature from it can satisfy the input's P2WPKH scriptPubKey.
    KeyDoesNotMatchInput,
};

// =============================================================================
// UTXO Structure (input for spending)
// =============================================================================

/// Unspent Transaction Output ready for spending
pub const SpendableUtxo = struct {
    /// Previous transaction ID (32 bytes, internal byte order)
    txid: [32]u8,
    /// Output index
    vout: u32,
    /// Value in satoshis
    value: u64,
    /// Public key hash (20 bytes for P2WPKH)
    pubkey_hash: [20]u8,
    /// Derivation path index (for key lookup)
    derivation_index: u32,
    /// nSequence value for this input. Defaults to `DEFAULT_SEQUENCE` (RBF
    /// enabled, no locktime). Must be set per-input for SIGHASH_ANYONECANPAY,
    /// CSV/CLTV consumption, or RBF-disabled signing — the BIP143 sighash and
    /// the serializer both read this field instead of a hardcoded global.
    sequence: u32 = DEFAULT_SEQUENCE,
};

// =============================================================================
// Output Destination
// =============================================================================

/// Transaction output destination. It holds its script itself, so a builder can be copied or
/// returned by value.
pub const TxDestination = struct {
    /// Value in satoshis
    value: u64,
    script: [OUTPUT_SCRIPT_CAPACITY]u8,
    script_len: u8,

    /// The locking script.
    pub fn scriptPubkey(self: *const TxDestination) []const u8 {
        return self.script[0..self.script_len];
    }
};

// =============================================================================
// Transaction Builder
// =============================================================================

/// Builder for constructing Bitcoin transactions
pub const TxBuilder = struct {
    const Self = @This();
    const MAX_INPUTS: usize = 256;
    const MAX_OUTPUTS: usize = 256;

    version: i32,
    inputs: [MAX_INPUTS]SpendableUtxo,
    input_count: usize,
    outputs: [MAX_OUTPUTS]TxDestination,
    output_count: usize,
    locktime: u32,

    /// Initialize a new transaction builder
    pub fn init() Self {
        return Self{
            .version = DEFAULT_VERSION,
            .inputs = undefined,
            .input_count = 0,
            .outputs = undefined,
            .output_count = 0,
            .locktime = 0,
        };
    }

    /// Add a P2WPKH input (UTXO to spend)
    pub fn addInput(self: *Self, utxo: SpendableUtxo) TxBuilderError!void {
        if (self.input_count >= MAX_INPUTS) {
            return TxBuilderError.TooManyInputs;
        }
        self.inputs[self.input_count] = utxo;
        self.input_count += 1;
    }

    /// Append an output whose script is `parts` one after the other, OUTPUT_SCRIPT_CAPACITY
    /// bytes at most.
    fn addOutput(self: *Self, value: u64, parts: []const []const u8) TxBuilderError!void {
        if (self.output_count >= MAX_OUTPUTS) return TxBuilderError.TooManyOutputs;
        const output = &self.outputs[self.output_count];
        output.value = value;
        var len: usize = 0;
        for (parts) |part| {
            @memcpy(output.script[len..][0..part.len], part);
            len += part.len;
        }
        output.script_len = @intCast(len);
        self.output_count += 1;
    }

    fn addPayment(self: *Self, value: u64, parts: []const []const u8) TxBuilderError!void {
        if (self.output_count >= MAX_OUTPUTS) return TxBuilderError.TooManyOutputs;
        if (value < DUST_LIMIT) return TxBuilderError.OutputBelowDust;
        return self.addOutput(value, parts);
    }

    /// Add a P2WPKH output (pay to pubkey hash): OP_0 <20-byte hash>
    pub fn addP2wpkhOutput(self: *Self, value: u64, pubkey_hash: *const [20]u8) TxBuilderError!void {
        return self.addPayment(value, &.{ &.{ 0x00, 0x14 }, pubkey_hash });
    }

    /// Add a P2PKH output (legacy pay to pubkey hash):
    /// OP_DUP OP_HASH160 <20-byte hash> OP_EQUALVERIFY OP_CHECKSIG
    pub fn addP2pkhOutput(self: *Self, value: u64, pubkey_hash: *const [20]u8) TxBuilderError!void {
        return self.addPayment(value, &.{ &.{ 0x76, 0xa9, 0x14 }, pubkey_hash, &.{ 0x88, 0xac } });
    }

    /// Add a P2TR output (bc1p...): OP_1 <32-byte x-only key>
    pub fn addP2trOutput(self: *Self, value: u64, x_only_pubkey: *const [32]u8) TxBuilderError!void {
        return self.addPayment(value, &.{ &.{ 0x51, 0x20 }, x_only_pubkey });
    }

    /// Add an OP_RETURN output of 0 satoshis with at most 80 bytes of data
    pub fn addOpReturnOutput(self: *Self, data: []const u8) TxBuilderError!void {
        if (self.output_count >= MAX_OUTPUTS) return TxBuilderError.TooManyOutputs;
        if (data.len > 80) return TxBuilderError.BufferTooSmall;
        const len = [1]u8{@intCast(data.len)};
        // OP_PUSHDATA1 (0x4c) from 76 bytes on.
        const push: []const u8 = if (data.len > 75) &.{0x4c} else &.{};
        return self.addOutput(0, &.{ &.{0x6a}, push, &len, data });
    }

    /// Sum of the values, or null when it does not fit in 64 bits. They come from a block
    /// explorer, and the release archives have no overflow checks.
    fn sumValues(items: anytype) ?u64 {
        var total: u64 = 0;
        for (items) |*item| total = std.math.add(u64, total, item.value) catch return null;
        return total;
    }

    /// Total input value; maxInt(u64) when it is that or more. signTransaction refuses a sum
    /// that does not fit.
    pub fn getTotalInputValue(self: *const Self) u64 {
        return sumValues(self.inputs[0..self.input_count]) orelse std.math.maxInt(u64);
    }

    /// Total output value; maxInt(u64) when it is that or more, as for the inputs.
    pub fn getTotalOutputValue(self: *const Self) u64 {
        return sumValues(self.outputs[0..self.output_count]) orelse std.math.maxInt(u64);
    }

    /// Calculate fee (inputs - outputs)
    pub fn getFee(self: *const Self) u64 {
        const input_val = self.getTotalInputValue();
        const output_val = self.getTotalOutputValue();
        if (input_val > output_val) {
            return input_val - output_val;
        }
        return 0;
    }

    /// Virtual size of the signed transaction with signatures of the greatest length (71 bytes
    /// of DER for a low-S signature, and the sighash type), so that a fee taken from it is
    /// never below the rate. A shorter signature makes the transaction at most a few vbytes
    /// smaller.
    pub fn estimateVsize(self: *const Self) usize {
        // Version, counts, each input's outpoint, empty scriptSig and sequence, locktime.
        var base_size: usize = 4 + varintSize(self.input_count) + self.input_count * 41 +
            varintSize(self.output_count) + 4;
        for (self.outputs[0..self.output_count]) |*output| {
            base_size += 8 + varintSize(output.script_len) + output.script_len;
        }
        // Marker and flag; for each input the item count and two pushes (72 and 33 bytes).
        const witness_size = 2 + self.input_count * (1 + 1 + 72 + 1 + 33);
        return (base_size * 4 + witness_size + 3) / 4;
    }
};

// =============================================================================
// BIP143 Sighash Computation
// =============================================================================

/// Mask that extracts the base sighash type from a `nHashType` byte/word.
const SIGHASH_BASE_MASK: u32 = 0x1f;

/// Returns true if `sighash_type` has the ANYONECANPAY flag set.
fn isAnyoneCanPay(sighash_type: u32) bool {
    return (sighash_type & SIGHASH_ANYONECANPAY) != 0;
}

/// Extract the base sighash type (ALL / NONE / SINGLE / unknown→ALL).
fn baseSighash(sighash_type: u32) u32 {
    return sighash_type & SIGHASH_BASE_MASK;
}

/// Compute BIP143 sighash for P2WPKH input.
///
/// This is the hash that gets signed for SegWit transactions. The function
/// honors `sighash_type` per BIP143:
///   * ANYONECANPAY  → hashPrevouts is 32-byte zero
///   * ANYONECANPAY | SINGLE | NONE → hashSequence is 32-byte zero
///   * SIGHASH_NONE → hashOutputs is 32-byte zero
///   * SIGHASH_SINGLE → hashOutputs is the single matching output, or 32-byte
///                      zero if input_index >= output_count.
///   * SIGHASH_ALL (or any other base) → hashOutputs is all outputs.
/// Per-input nSequence (preimage step 7) is read from the SpendableUtxo, not
/// hardcoded.
pub fn computeSighashBip143(
    builder: *const TxBuilder,
    input_index: usize,
    private_key: *const [32]u8,
    sighash_type: u32,
) TxBuilderError![32]u8 {
    if (input_index >= builder.input_count) {
        return TxBuilderError.NoInputs;
    }

    const input = &builder.inputs[input_index];

    // The key must own the input: P2WPKH locks to hash160(pubkey), so a signature from any
    // other key yields a transaction every node rejects. Both hashes are public.
    const pubkey = derivePublicKey(private_key) catch return TxBuilderError.InvalidPrivateKey;
    if (!crypto.timing_safe.eql([20]u8, hash160(&pubkey), input.pubkey_hash)) {
        return TxBuilderError.KeyDoesNotMatchInput;
    }

    // Build the scriptCode for P2WPKH: OP_DUP OP_HASH160 <20-byte-hash> OP_EQUALVERIFY OP_CHECKSIG
    var script_code: [25]u8 = undefined;
    script_code[0] = 0x76; // OP_DUP
    script_code[1] = 0xa9; // OP_HASH160
    script_code[2] = 0x14; // Push 20 bytes
    @memcpy(script_code[3..23], &input.pubkey_hash);
    script_code[23] = 0x88; // OP_EQUALVERIFY
    script_code[24] = 0xac; // OP_CHECKSIG

    // BIP143 preimage components:
    // 1. nVersion (4 bytes)
    // 2. hashPrevouts (32 bytes)
    // 3. hashSequence (32 bytes)
    // 4. outpoint (36 bytes)
    // 5. scriptCode (variable)
    // 6. amount (8 bytes)
    // 7. nSequence (4 bytes)
    // 8. hashOutputs (32 bytes)
    // 9. nLocktime (4 bytes)
    // 10. sighash type (4 bytes)

    var hasher = Sha256.init(.{});

    // 1. nVersion
    var version_bytes: [4]u8 = undefined;
    std.mem.writeInt(i32, &version_bytes, builder.version, .little);
    hasher.update(&version_bytes);

    // 2. hashPrevouts
    const hash_prevouts = computeHashPrevouts(builder, sighash_type);
    hasher.update(&hash_prevouts);

    // 3. hashSequence
    const hash_sequence = computeHashSequence(builder, sighash_type);
    hasher.update(&hash_sequence);

    // 4. outpoint (txid + vout)
    hasher.update(&input.txid);
    var vout_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &vout_bytes, input.vout, .little);
    hasher.update(&vout_bytes);

    // 5. scriptCode
    hasher.update(&[_]u8{25}); // varint length
    hasher.update(&script_code);

    // 6. amount
    var amount_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &amount_bytes, input.value, .little);
    hasher.update(&amount_bytes);

    // 7. nSequence — per-input, not the global default.
    var seq_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &seq_bytes, input.sequence, .little);
    hasher.update(&seq_bytes);

    // 8. hashOutputs
    const hash_outputs = computeHashOutputs(builder, sighash_type, input_index);
    hasher.update(&hash_outputs);

    // 9. nLocktime
    var locktime_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &locktime_bytes, builder.locktime, .little);
    hasher.update(&locktime_bytes);

    // 10. sighash type
    var sighash_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &sighash_bytes, sighash_type, .little);
    hasher.update(&sighash_bytes);

    // First SHA256
    var first_hash: [32]u8 = undefined;
    hasher.final(&first_hash);

    // Double SHA256
    var final_hash: [32]u8 = undefined;
    Sha256.hash(&first_hash, &final_hash, .{});

    return final_hash;
}

/// Compute hashPrevouts per BIP143: 32 zero bytes if ANYONECANPAY is set,
/// otherwise SHA256d(concat of all input outpoints).
fn computeHashPrevouts(builder: *const TxBuilder, sighash_type: u32) [32]u8 {
    if (isAnyoneCanPay(sighash_type)) return @splat(0);

    var hasher = Sha256.init(.{});

    for (builder.inputs[0..builder.input_count]) |input| {
        hasher.update(&input.txid);
        var vout_bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &vout_bytes, input.vout, .little);
        hasher.update(&vout_bytes);
    }

    var first_hash: [32]u8 = undefined;
    hasher.final(&first_hash);

    var result: [32]u8 = undefined;
    Sha256.hash(&first_hash, &result, .{});
    return result;
}

/// Compute hashSequence per BIP143: 32 zero bytes if ANYONECANPAY, SINGLE, or
/// NONE is in effect, otherwise SHA256d(concat of every input's per-input
/// nSequence).
fn computeHashSequence(builder: *const TxBuilder, sighash_type: u32) [32]u8 {
    const base = baseSighash(sighash_type);
    if (isAnyoneCanPay(sighash_type) or base == SIGHASH_SINGLE or base == SIGHASH_NONE) {
        return @splat(0);
    }

    var hasher = Sha256.init(.{});

    for (builder.inputs[0..builder.input_count]) |input| {
        var seq_bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &seq_bytes, input.sequence, .little);
        hasher.update(&seq_bytes);
    }

    var first_hash: [32]u8 = undefined;
    hasher.final(&first_hash);

    var result: [32]u8 = undefined;
    Sha256.hash(&first_hash, &result, .{});
    return result;
}

/// Compute hashOutputs per BIP143.
///   * SIGHASH_NONE → 32-byte zero (sender doesn't commit to any output).
///   * SIGHASH_SINGLE with input_index < output_count → SHA256d of just the
///     output at the same index.
///   * SIGHASH_SINGLE with input_index >= output_count → 32-byte zero.
///   * Any other base (ALL or unknown) → SHA256d of all serialized outputs.
fn computeHashOutputs(builder: *const TxBuilder, sighash_type: u32, input_index: usize) [32]u8 {
    const base = baseSighash(sighash_type);

    if (base == SIGHASH_NONE) return @splat(0);

    if (base == SIGHASH_SINGLE) {
        if (input_index >= builder.output_count) return @splat(0);
        var hasher = Sha256.init(.{});
        feedOutputToHasher(&hasher, &builder.outputs[input_index]);

        var first_hash: [32]u8 = undefined;
        hasher.final(&first_hash);

        var result: [32]u8 = undefined;
        Sha256.hash(&first_hash, &result, .{});
        return result;
    }

    // ALL (or any unrecognized base) commits to every output.
    var hasher = Sha256.init(.{});
    for (builder.outputs[0..builder.output_count]) |*output| {
        feedOutputToHasher(&hasher, output);
    }

    var first_hash: [32]u8 = undefined;
    hasher.final(&first_hash);

    var result: [32]u8 = undefined;
    Sha256.hash(&first_hash, &result, .{});
    return result;
}

/// Append a serialized (value || varint(scriptLen) || script) output to a hasher.
fn feedOutputToHasher(hasher: *Sha256, output: *const TxDestination) void {
    var value_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &value_bytes, output.value, .little);
    hasher.update(&value_bytes);

    const script = output.scriptPubkey();
    comptime std.debug.assert(OUTPUT_SCRIPT_CAPACITY < 0xfd); // One byte holds every length.
    hasher.update(&[_]u8{@intCast(script.len)});
    hasher.update(script);
}

// =============================================================================
// ECDSA Signing
// =============================================================================

/// floor(n / 2), big-endian: the largest s BIP-62/146 low-S allows.
const HALF_ORDER = [32]u8{
    0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0x5D, 0x57, 0x6E, 0x73, 0x57, 0xA4, 0x50, 0x1D,
    0xDF, 0xE9, 0x2F, 0x46, 0x68, 0x1B, 0x20, 0xA0,
};

/// Sign a 32-byte digest with a private key: ECDSA over secp256k1 with the RFC 6979 section 3.2
/// deterministic nonce (HMAC-SHA256 DRBG). Returns r || s with s normalised to low-S
/// (s <= n/2, BIP-62/146), the only form Bitcoin relays; signatureToDer normalises again for
/// signatures from elsewhere. Together they produce the bytes libsecp256k1's
/// secp256k1_ecdsa_sign does, so Bitcoin Core's published signatures (BIP-143) and the
/// tiny-secp256k1 fixtures reproduce exactly (src/conformance.zig, test below).
///
/// This used to call std's Ecdsa.signPrehashed, whose deterministic nonce is NOT RFC 6979: it
/// HMACs V || 0x00 || Z || x || h with a 32-byte noise block Z (zeros when no noise is given),
/// so every signature differed from every other wallet's for the same key and digest. Those
/// signatures were valid; they were not the documented ones.
///
/// The digest is signed as-is (consensus verifies ECDSA over the raw sighash; hashing it again
/// would produce signatures every node rejects).
pub fn signHash(hash: *const [32]u8, private_key: *const [32]u8) TxBuilderError![64]u8 {
    const Scalar = Secp256k1.scalar.Scalar;
    const zero16: [16]u8 = @splat(0);

    var d = Scalar.fromBytes(private_key.*, .big) catch return TxBuilderError.InvalidPrivateKey;
    defer crypto.secureZero(u8, std.mem.asBytes(&d));
    if (d.isZero()) return TxBuilderError.InvalidPrivateKey;

    // z = bits2int(h) mod n; with qlen = hlen = 256 bits2int is the identity.
    const z = Scalar.fromBytes48(zero16 ++ hash.*, .big);

    var drbg = Rfc6979.init(private_key, &z.toBytes(.big));
    defer drbg.scrub();
    while (true) {
        var k_bytes = drbg.generate();
        defer crypto.secureZero(u8, &k_bytes);
        // k must lie in [1, n-1]; otherwise RFC 6979 step h.3 asks for the next candidate.
        var k = Scalar.fromBytes(k_bytes, .big) catch {
            drbg.reseed();
            continue;
        };
        defer crypto.secureZero(u8, std.mem.asBytes(&k));
        if (k.isZero()) {
            drbg.reseed();
            continue;
        }
        var k_be = k.toBytes(.big);
        defer crypto.secureZero(u8, &k_be);
        const point = Secp256k1.basePoint.mul(k_be, .big) catch return TxBuilderError.SigningFailed;
        const r = Scalar.fromBytes48(zero16 ++ point.affineCoordinates().x.toBytes(.big), .big);
        const s = k.invert().mul(z.add(r.mul(d)));
        if (r.isZero() or s.isZero()) {
            // Probability ~2^-256; libsecp256k1 likewise draws the next RFC 6979 output.
            drbg.reseed();
            continue;
        }
        // s and n - s both verify. The signature is published, so branching on it leaks nothing.
        const s_high = std.mem.order(u8, &s.toBytes(.big), &HALF_ORDER) == .gt;
        return r.toBytes(.big) ++ (if (s_high) s.neg() else s).toBytes(.big);
    }
}

/// RFC 6979 section 3.2 HMAC-DRBG for qlen = hlen = 256 (secp256k1 with HMAC-SHA256).
const Rfc6979 = struct {
    const Hmac = crypto.auth.hmac.sha2.HmacSha256;
    v: [32]u8,
    k: [32]u8,

    /// Steps b-g: x = int2octets(private key), h = bits2octets(digest).
    fn init(x: *const [32]u8, h: *const [32]u8) Rfc6979 {
        var self = Rfc6979{ .v = @splat(0x01), .k = @splat(0x00) };
        for ([_]u8{ 0x00, 0x01 }) |sep| {
            var mac = Hmac.init(&self.k);
            defer crypto.secureZero(u8, std.mem.asBytes(&mac));
            mac.update(&self.v);
            mac.update(&[_]u8{sep});
            mac.update(x);
            mac.update(h);
            mac.final(&self.k);
            Hmac.create(&self.v, &self.v, &self.k);
        }
        return self;
    }

    /// Step h.2: one candidate (tlen = qlen = 256, so a single V suffices).
    fn generate(self: *Rfc6979) [32]u8 {
        Hmac.create(&self.v, &self.v, &self.k);
        return self.v;
    }

    /// Step h.3: K = HMAC_K(V || 0x00); V = HMAC_K(V).
    fn reseed(self: *Rfc6979) void {
        var mac = Hmac.init(&self.k);
        defer crypto.secureZero(u8, std.mem.asBytes(&mac));
        mac.update(&self.v);
        mac.update(&[_]u8{0x00});
        mac.final(&self.k);
        Hmac.create(&self.v, &self.v, &self.k);
    }

    fn scrub(self: *Rfc6979) void {
        crypto.secureZero(u8, &self.v);
        crypto.secureZero(u8, &self.k);
    }
};

/// Derive compressed public key from private key. A key outside 1...n-1 is InvalidPrivateKey,
/// as signHash has it: std's ecdsa.KeyPair would reduce it and give the public key, and so an
/// address, of another private key.
pub fn derivePublicKey(private_key: *const [32]u8) TxBuilderError![33]u8 {
    return bip32.derivePublicKey(private_key) catch TxBuilderError.InvalidPrivateKey;
}

/// Convert signature to DER format (for Bitcoin)
/// Enforces low-S per BIP 62/146 (S must be <= N/2). An S that is not below N is no
/// signature and is refused with SerializationFailed.
pub fn signatureToDer(sig: *const [64]u8, out: []u8) TxBuilderError!usize {
    if (out.len < 72) return TxBuilderError.BufferTooSmall;

    const r = sig[0..32];

    // Enforce low-S: if S > N/2, replace with N - S (BIP 62), as signHash does.
    const s_scalar = Secp256k1.scalar.Scalar.fromBytes(sig[32..64].*, .big) catch
        return TxBuilderError.SerializationFailed;
    const s_high = std.mem.order(u8, sig[32..64], &HALF_ORDER) == .gt;
    const s_bytes = (if (s_high) s_scalar.neg() else s_scalar).toBytes(.big);

    const s = &s_bytes;

    // Determine R length (may need padding if high bit set)
    var r_len: usize = 32;
    var r_start: usize = 0;

    // Skip leading zeros in R
    while (r_start < 31 and r[r_start] == 0) : (r_start += 1) {}
    r_len = 32 - r_start;

    // Add padding byte if high bit set
    const r_pad: usize = if (r[r_start] & 0x80 != 0) 1 else 0;

    // Determine S length
    var s_len: usize = 32;
    var s_start: usize = 0;

    // Skip leading zeros in S
    while (s_start < 31 and s[s_start] == 0) : (s_start += 1) {}
    s_len = 32 - s_start;

    // Add padding byte if high bit set
    const s_pad: usize = if (s[s_start] & 0x80 != 0) 1 else 0;

    // Inner content length: (tag + len + r_pad + r_data) + (tag + len + s_pad + s_data)
    const inner_len = 2 + r_pad + r_len + 2 + s_pad + s_len;

    var pos: usize = 0;

    // SEQUENCE tag
    out[pos] = 0x30;
    pos += 1;

    // SEQUENCE length (inner content only, not including this header)
    out[pos] = @intCast(inner_len);
    pos += 1;

    // INTEGER tag for R
    out[pos] = 0x02;
    pos += 1;

    // R length
    out[pos] = @intCast(r_len + r_pad);
    pos += 1;

    // R padding if needed
    if (r_pad == 1) {
        out[pos] = 0x00;
        pos += 1;
    }

    // R value
    @memcpy(out[pos .. pos + r_len], r[r_start .. r_start + r_len]);
    pos += r_len;

    // INTEGER tag for S
    out[pos] = 0x02;
    pos += 1;

    // S length
    out[pos] = @intCast(s_len + s_pad);
    pos += 1;

    // S padding if needed
    if (s_pad == 1) {
        out[pos] = 0x00;
        pos += 1;
    }

    // S value
    @memcpy(out[pos .. pos + s_len], s[s_start .. s_start + s_len]);
    pos += s_len;

    return pos;
}

// =============================================================================
// Transaction Serialization
// =============================================================================

/// Signed input with witness data
pub const SignedInput = struct {
    /// DER-encoded signature + sighash type
    signature: [73]u8,
    sig_len: usize,
    /// Compressed public key
    pubkey: [33]u8,
};

/// Exact number of bytes `serializeSignedTransaction` writes for this builder and these
/// witnesses. Every `sig_len` must be at most `SignedInput.signature.len`; with at most 256
/// inputs and 256 outputs of at most 83-byte scripts the sum cannot overflow a 32-bit usize.
pub fn serializedSignedSize(builder: *const TxBuilder, signed_inputs: []const SignedInput) usize {
    var size: usize = 4 + 2; // version, SegWit marker and flag
    // Each input: txid, vout, empty scriptSig length, nSequence.
    size += varintSize(builder.input_count) + builder.input_count * (32 + 4 + 1 + 4);
    size += varintSize(builder.output_count);
    for (builder.outputs[0..builder.output_count]) |*output| {
        size += 8 + varintSize(output.script_len) + output.script_len;
    }
    // Each witness: item count, signature push, 33-byte pubkey push.
    for (signed_inputs) |signed| {
        size += 1 + varintSize(signed.sig_len) + signed.sig_len + 1 + 33;
    }
    return size + 4; // locktime
}

/// Serialize a signed transaction to bytes. Refuses with `BufferTooSmall`, writing nothing,
/// unless `out` holds at least `serializedSignedSize` bytes.
pub fn serializeSignedTransaction(
    builder: *const TxBuilder,
    signed_inputs: []const SignedInput,
    out: []u8,
) TxBuilderError!usize {
    if (builder.input_count == 0) return TxBuilderError.NoInputs;
    if (builder.output_count == 0) return TxBuilderError.NoOutputs;
    if (signed_inputs.len != builder.input_count) return TxBuilderError.NoInputs;
    for (signed_inputs) |signed| {
        if (signed.sig_len > signed.signature.len) return TxBuilderError.SerializationFailed;
    }
    const size = serializedSignedSize(builder, signed_inputs);
    if (out.len < size) return TxBuilderError.BufferTooSmall;

    var pos: usize = 0;

    // Version (4 bytes, little-endian)
    std.mem.writeInt(i32, out[pos..][0..4], builder.version, .little);
    pos += 4;

    // SegWit marker and flag
    out[pos] = 0x00; // marker
    pos += 1;
    out[pos] = 0x01; // flag
    pos += 1;

    // Input count (varint)
    pos += writeVarint(out[pos..], builder.input_count);

    // Inputs
    for (builder.inputs[0..builder.input_count]) |input| {
        // Previous output txid
        @memcpy(out[pos .. pos + 32], &input.txid);
        pos += 32;

        // Previous output index
        std.mem.writeInt(u32, out[pos..][0..4], input.vout, .little);
        pos += 4;

        // scriptSig (empty for SegWit)
        out[pos] = 0x00;
        pos += 1;

        // Per-input nSequence — must match what the sighash was computed over.
        std.mem.writeInt(u32, out[pos..][0..4], input.sequence, .little);
        pos += 4;
    }

    // Output count (varint)
    pos += writeVarint(out[pos..], builder.output_count);

    // Outputs
    for (builder.outputs[0..builder.output_count]) |*output| {
        // Value
        std.mem.writeInt(u64, out[pos..][0..8], output.value, .little);
        pos += 8;

        // Script length and script
        const script = output.scriptPubkey();
        pos += writeVarint(out[pos..], script.len);
        @memcpy(out[pos..][0..script.len], script);
        pos += script.len;
    }

    // Witness data (for each input)
    for (signed_inputs) |signed| {
        // Number of witness items (2 for P2WPKH: signature + pubkey)
        out[pos] = 0x02;
        pos += 1;

        // Signature (length + data)
        pos += writeVarint(out[pos..], signed.sig_len);
        @memcpy(out[pos .. pos + signed.sig_len], signed.signature[0..signed.sig_len]);
        pos += signed.sig_len;

        // Public key (length + data)
        out[pos] = 33;
        pos += 1;
        @memcpy(out[pos .. pos + 33], &signed.pubkey);
        pos += 33;
    }

    // Locktime
    std.mem.writeInt(u32, out[pos..][0..4], builder.locktime, .little);
    pos += 4;

    std.debug.assert(pos == size);
    return pos;
}

/// Bytes `writeVarint` uses for `value`.
fn varintSize(value: usize) usize {
    if (value < 0xfd) return 1;
    if (value <= 0xffff) return 3;
    if (value <= 0xffffffff) return 5;
    return 9;
}

/// Write a varint to buffer, return bytes written
fn writeVarint(out: []u8, value: usize) usize {
    if (value < 0xfd) {
        out[0] = @intCast(value);
        return 1;
    } else if (value <= 0xffff) {
        out[0] = 0xfd;
        std.mem.writeInt(u16, out[1..3], @intCast(value), .little);
        return 3;
    } else if (value <= 0xffffffff) {
        out[0] = 0xfe;
        std.mem.writeInt(u32, out[1..5], @intCast(value), .little);
        return 5;
    } else {
        out[0] = 0xff;
        std.mem.writeInt(u64, out[1..9], @intCast(value), .little);
        return 9;
    }
}

// =============================================================================
// High-Level API: Sign Transaction
// =============================================================================

/// Sign all inputs and return serialized transaction
/// private_keys should be indexed by derivation_index from each input
pub fn signTransaction(
    builder: *const TxBuilder,
    private_keys: []const [32]u8,
    out: []u8,
) TxBuilderError!usize {
    if (builder.input_count == 0) return TxBuilderError.NoInputs;
    if (builder.output_count == 0) return TxBuilderError.NoOutputs;

    // Check we have enough funds
    const paid_in = TxBuilder.sumValues(builder.inputs[0..builder.input_count]) orelse return TxBuilderError.InsufficientFunds;
    const paid_out = TxBuilder.sumValues(builder.outputs[0..builder.output_count]) orelse return TxBuilderError.InsufficientFunds;
    if (paid_in < paid_out) return TxBuilderError.InsufficientFunds;

    var signed_inputs: [TxBuilder.MAX_INPUTS]SignedInput = undefined;

    // Sign each input
    for (builder.inputs[0..builder.input_count], 0..) |input, i| {
        // Get the private key for this input
        if (input.derivation_index >= private_keys.len) {
            return TxBuilderError.InvalidPrivateKey;
        }
        const private_key = &private_keys[input.derivation_index];

        // Compute sighash
        const sighash = try computeSighashBip143(builder, i, private_key, SIGHASH_ALL);

        // Sign
        const sig_compact = try signHash(&sighash, private_key);

        // Convert to DER
        var der_sig: [72]u8 = undefined;
        const der_len = try signatureToDer(&sig_compact, &der_sig);

        // Add sighash type byte
        @memcpy(signed_inputs[i].signature[0..der_len], der_sig[0..der_len]);
        signed_inputs[i].signature[der_len] = @intCast(SIGHASH_ALL);
        signed_inputs[i].sig_len = der_len + 1;

        // Get public key
        signed_inputs[i].pubkey = try derivePublicKey(private_key);
    }

    // Serialize
    return serializeSignedTransaction(builder, signed_inputs[0..builder.input_count], out);
}

// NOTE: The transaction-id computation lives in `transaction.zig`
// (`computeTxid`), which performs correct BIP141 witness stripping for both
// legacy and SegWit transactions. The previous `calculateTxid` here fed
// `serialized_tx[0..4]` and then the *entire* buffer into the same hasher —
// hashing the version bytes twice and never stripping the witness — so it
// produced a wrong digest for every transaction. It was unused (no FFI export
// routed to it) and has been removed rather than left as a landmine.

// =============================================================================
// Tests
// =============================================================================

test "derive public key" {
    // Test vector
    const private_key = [_]u8{
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01,
    };

    const pubkey = try derivePublicKey(&private_key);

    // Generator point public key (compressed) starts with 0x02 or 0x03
    try std.testing.expect(pubkey[0] == 0x02 or pubkey[0] == 0x03);
    try std.testing.expect(pubkey.len == 33);
}

test "tx builder basic" {
    var builder = TxBuilder.init();

    const utxo = SpendableUtxo{
        .txid = @splat(0x01),
        .vout = 0,
        .value = 100000,
        .pubkey_hash = @splat(0x02),
        .derivation_index = 0,
    };

    try builder.addInput(utxo);

    const dest_hash: [20]u8 = @splat(0x03);
    try builder.addP2wpkhOutput(90000, &dest_hash);

    try std.testing.expectEqual(@as(usize, 1), builder.input_count);
    try std.testing.expectEqual(@as(usize, 1), builder.output_count);
    try std.testing.expectEqual(@as(u64, 100000), builder.getTotalInputValue());
    try std.testing.expectEqual(@as(u64, 90000), builder.getTotalOutputValue());
    try std.testing.expectEqual(@as(u64, 10000), builder.getFee());
}

test "signature to DER" {
    // Test with a known signature
    const sig = [_]u8{
        // R (32 bytes)
        0x30, 0x44, 0x02, 0x20, 0x01, 0x02, 0x03, 0x04,
        0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c,
        0x0d, 0x0e, 0x0f, 0x10, 0x11, 0x12, 0x13, 0x14,
        0x15, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1c,
        // S (32 bytes)
        0x1d, 0x1e, 0x1f, 0x20, 0x21, 0x22, 0x23, 0x24,
        0x25, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x2b, 0x2c,
        0x2d, 0x2e, 0x2f, 0x30, 0x31, 0x32, 0x33, 0x34,
        0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x3b, 0x3c,
    };

    var der: [72]u8 = undefined;
    const len = try signatureToDer(&sig, &der);

    // DER signature starts with 0x30 (SEQUENCE)
    try std.testing.expect(der[0] == 0x30);
    try std.testing.expect(len > 0 and len <= 72);
}

test "signatureToDer: a high S is encoded as n - S, an S not below n is refused" {
    // Oracle: plain u256 arithmetic, independent of the Scalar type signatureToDer uses.
    const n: u256 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
    const r: [32]u8 = @as([31]u8, @splat(0)) ++ [_]u8{0x2a};
    for ([_]u256{ 1, n / 2, n / 2 + 1, n / 2 + 0x1234, n - 2, n - 1 }) |s_value| {
        var sig: [64]u8 = undefined;
        sig[0..32].* = r;
        std.mem.writeInt(u256, sig[32..64], s_value, .big);
        var der: [72]u8 = undefined;
        const len = try signatureToDer(&sig, &der);
        // 30 len 02 01 2a 02 slen s...: R is the single byte 0x2a.
        const s_len = der[6];
        var s_der: [33]u8 = @splat(0);
        @memcpy(s_der[33 - s_len ..], der[7..][0..s_len]);
        try std.testing.expectEqual(len, 7 + @as(usize, s_len));
        const expected = if (s_value > n / 2) n - s_value else s_value;
        try std.testing.expectEqual(expected, std.mem.readInt(u264, &s_der, .big));
    }
    for ([_]u256{ n, n + 1, std.math.maxInt(u256) }) |s_value| {
        var sig: [64]u8 = undefined;
        sig[0..32].* = r;
        std.mem.writeInt(u256, sig[32..64], s_value, .big);
        var der: [72]u8 = undefined;
        try std.testing.expectError(error.SerializationFailed, signatureToDer(&sig, &der));
    }
}

test "estimate vsize" {
    var builder = TxBuilder.init();

    // Add 2 inputs
    for (0..2) |i| {
        const utxo = SpendableUtxo{
            .txid = @splat(@intCast(i)),
            .vout = 0,
            .value = 50000,
            .pubkey_hash = @splat(0x02),
            .derivation_index = @intCast(i),
        };
        try builder.addInput(utxo);
    }

    // Add 2 outputs
    const dest_hash: [20]u8 = @splat(0x03);
    try builder.addP2wpkhOutput(40000, &dest_hash);
    try builder.addP2wpkhOutput(50000, &dest_hash);

    const vsize = builder.estimateVsize();

    // 2-in 2-out P2WPKH should be around 208 vbytes
    try std.testing.expect(vsize >= 180 and vsize <= 250);
}

test "varint encoding" {
    var buf: [10]u8 = undefined;

    // Single byte
    const len1 = writeVarint(&buf, 100);
    try std.testing.expectEqual(@as(usize, 1), len1);
    try std.testing.expectEqual(@as(u8, 100), buf[0]);

    // Two bytes
    const len2 = writeVarint(&buf, 300);
    try std.testing.expectEqual(@as(usize, 3), len2);
    try std.testing.expectEqual(@as(u8, 0xfd), buf[0]);
}

// =============================================================================
// BIP143 sighash variant tests
// =============================================================================

const TEST_PRIVKEY: [32]u8 = blk: {
    var k: [32]u8 = @splat(0);
    k[31] = 0x01; // smallest valid scalar
    break :blk k;
};

fn buildVariantBuilder() !TxBuilder {
    var builder = TxBuilder.init();
    builder.locktime = 0;
    // Both inputs belong to TEST_PRIVKEY, which computeSighashBip143 checks.
    const owner = hash160(&(try derivePublicKey(&TEST_PRIVKEY)));

    // Two inputs, two outputs, distinct sequences so the prevouts/sequence
    // commitments differ between variants in observable ways.
    try builder.addInput(.{
        .txid = @splat(0xa1),
        .vout = 0,
        .value = 100000,
        .pubkey_hash = owner,
        .derivation_index = 0,
        .sequence = 0xfffffffe, // RBF-disabled
    });
    try builder.addInput(.{
        .txid = @splat(0xb2),
        .vout = 1,
        .value = 50000,
        .pubkey_hash = owner,
        .derivation_index = 1,
        .sequence = DEFAULT_SEQUENCE,
    });

    const dest_a: [20]u8 = @splat(0xc3);
    const dest_b: [20]u8 = @splat(0xd4);
    try builder.addP2wpkhOutput(80000, &dest_a);
    try builder.addP2wpkhOutput(60000, &dest_b);

    return builder;
}

test "BIP143 sighash variants - hashes diverge per sighash type" {
    // The sighash for the same input MUST differ across SIGHASH_ALL,
    // SIGHASH_NONE, SIGHASH_SINGLE, and ANYONECANPAY combinations, because each
    // variant commits to a different subset of the transaction. If the helpers
    // were still hardcoded to SIGHASH_ALL semantics (the pre-fix behavior),
    // these would collide.
    const builder = try buildVariantBuilder();

    const h_all = try computeSighashBip143(&builder, 0, &TEST_PRIVKEY, SIGHASH_ALL);
    const h_none = try computeSighashBip143(&builder, 0, &TEST_PRIVKEY, SIGHASH_NONE);
    const h_single = try computeSighashBip143(&builder, 0, &TEST_PRIVKEY, SIGHASH_SINGLE);
    const h_all_acp = try computeSighashBip143(&builder, 0, &TEST_PRIVKEY, SIGHASH_ALL | SIGHASH_ANYONECANPAY);
    const h_none_acp = try computeSighashBip143(&builder, 0, &TEST_PRIVKEY, SIGHASH_NONE | SIGHASH_ANYONECANPAY);
    const h_single_acp = try computeSighashBip143(&builder, 0, &TEST_PRIVKEY, SIGHASH_SINGLE | SIGHASH_ANYONECANPAY);

    // All six must be distinct.
    const hashes = [_][32]u8{ h_all, h_none, h_single, h_all_acp, h_none_acp, h_single_acp };
    for (hashes, 0..) |a, i| {
        for (hashes[i + 1 ..]) |b| {
            try std.testing.expect(!std.mem.eql(u8, &a, &b));
        }
    }
}

test "BIP143 sighash ANYONECANPAY zeros hashPrevouts" {
    const builder = try buildVariantBuilder();

    // With ANYONECANPAY set, hashPrevouts must be 32 zero bytes regardless of
    // how many inputs the builder has.
    const prevouts = computeHashPrevouts(&builder, SIGHASH_ALL | SIGHASH_ANYONECANPAY);
    try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0))), &prevouts);

    // Without ANYONECANPAY, hashPrevouts is the real commitment and must NOT
    // be all-zero for our non-empty input set.
    const real = computeHashPrevouts(&builder, SIGHASH_ALL);
    var all_zero = true;
    for (real) |b| if (b != 0) {
        all_zero = false;
        break;
    };
    try std.testing.expect(!all_zero);
}

test "BIP143 sighash SINGLE and NONE zero hashSequence" {
    const builder = try buildVariantBuilder();

    // ALL → real sequence commitment (non-zero for a builder with inputs).
    const seq_all = computeHashSequence(&builder, SIGHASH_ALL);
    var seq_all_zero = true;
    for (seq_all) |b| if (b != 0) {
        seq_all_zero = false;
        break;
    };
    try std.testing.expect(!seq_all_zero);

    // SINGLE / NONE / ANYONECANPAY → all-zero sequence commitment.
    try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0))), &computeHashSequence(&builder, SIGHASH_SINGLE));
    try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0))), &computeHashSequence(&builder, SIGHASH_NONE));
    try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0))), &computeHashSequence(&builder, SIGHASH_ALL | SIGHASH_ANYONECANPAY));
}

test "BIP143 sighash hashOutputs - ALL vs SINGLE vs NONE" {
    const builder = try buildVariantBuilder();

    // SIGHASH_NONE → all zeros.
    try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0))), &computeHashOutputs(&builder, SIGHASH_NONE, 0));

    // SIGHASH_SINGLE with input_index < output_count → just that output.
    const single_0 = computeHashOutputs(&builder, SIGHASH_SINGLE, 0);
    const single_1 = computeHashOutputs(&builder, SIGHASH_SINGLE, 1);
    try std.testing.expect(!std.mem.eql(u8, &single_0, &single_1));
    try std.testing.expect(!std.mem.eql(u8, &single_0, &(@as([32]u8, @splat(0)))));

    // SIGHASH_SINGLE with input_index >= output_count → zeros (BIP143 fallback).
    try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0))), &computeHashOutputs(&builder, SIGHASH_SINGLE, 2));

    // SIGHASH_ALL → all outputs, different from any single-output commitment.
    const all_out = computeHashOutputs(&builder, SIGHASH_ALL, 0);
    try std.testing.expect(!std.mem.eql(u8, &all_out, &single_0));
    try std.testing.expect(!std.mem.eql(u8, &all_out, &single_1));
    try std.testing.expect(!std.mem.eql(u8, &all_out, &(@as([32]u8, @splat(0)))));
}

test "BIP143 sighash uses per-input sequence" {
    // Two builders identical except for input[0].sequence. The sighash MUST
    // differ — proving step 7 (nSequence) reads input.sequence and not a
    // hardcoded DEFAULT_SEQUENCE.
    var a = try buildVariantBuilder();
    var b = try buildVariantBuilder();
    b.inputs[0].sequence = 0x00000001; // any value != a.inputs[0].sequence

    const h_a = try computeSighashBip143(&a, 0, &TEST_PRIVKEY, SIGHASH_ALL);
    const h_b = try computeSighashBip143(&b, 0, &TEST_PRIVKEY, SIGHASH_ALL);

    try std.testing.expect(!std.mem.eql(u8, &h_a, &h_b));
}

test "BIP-143 native P2WPKH published vector: intermediate hashes, sighash, pubkey, signature over raw digest" {
    // Vectors verbatim from the BIP-143 "Native P2WPKH" worked example:
    // https://github.com/bitcoin/bips/blob/master/bip-0143.mediawiki
    //
    // The relational tests above prove the sighash VARIES correctly per flag;
    // this proves the bytes are the spec's bytes, and — the load-bearing part —
    // that the signature is ECDSA over the RAW 32-byte digest (what Bitcoin
    // consensus verifies). std Ecdsa.sign() hashes its input internally, so a
    // sign() call on an already-double-SHA256'd sighash produces signatures
    // that pass every same-API round-trip test yet are rejected by every
    // Bitcoin node. verifyPrehashed() is the consensus-equivalent oracle.
    var builder = TxBuilder.init();
    builder.version = 1;
    builder.locktime = 0x11;

    var txid0: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&txid0, "fff7f7881a8099afa6940d42d1e7f6362bec38171ea3edf433541db4e4ad969f");
    var txid1: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&txid1, "ef51e1b804cc89d182d279655c3aa89e815b1b309fe287d9b2b55d57b90ec68a");
    var pkh1: [20]u8 = undefined;
    _ = try std.fmt.hexToBytes(&pkh1, "1d0f172a0ecb48aee1be1f2687d2963ae33f71a1");

    // Input 0 is P2PK in the spec; only its outpoint + nSequence feed the
    // input-1 sighash (via hashPrevouts / hashSequence), so its value and
    // pubkey_hash are irrelevant here and left zero. Spec wire bytes for its
    // nSequence are `eeffffff` = consensus integer 0xffffffee.
    try builder.addInput(.{
        .txid = txid0,
        .vout = 0,
        .value = 0,
        .pubkey_hash = @splat(0),
        .derivation_index = 0,
        .sequence = 0xffffffee,
    });
    try builder.addInput(.{
        .txid = txid1,
        .vout = 1,
        .value = 600_000_000,
        .pubkey_hash = pkh1,
        .derivation_index = 1,
        .sequence = 0xffffffff,
    });

    var out_pkh0: [20]u8 = undefined;
    _ = try std.fmt.hexToBytes(&out_pkh0, "8280b37df378db99f66f85c95a783a76ac7a6d59");
    var out_pkh1: [20]u8 = undefined;
    _ = try std.fmt.hexToBytes(&out_pkh1, "3bde42dbee7e4dbe6a21b2d50ce2f0167faa8159");
    try builder.addP2pkhOutput(0x0006b22c20, &out_pkh0);
    try builder.addP2pkhOutput(0x000d519390, &out_pkh1);

    // Intermediate hashes, verbatim from the spec.
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "96b827c8483d4e9b96712b6713a7b68d6e8003a781feba36c31143470b4efd37");
    try std.testing.expectEqualSlices(u8, &expected, &computeHashPrevouts(&builder, SIGHASH_ALL));
    _ = try std.fmt.hexToBytes(&expected, "52b0a642eea2fb7ae638c36f6252b6750293dbe574a806984b8e4d8548339a3b");
    try std.testing.expectEqualSlices(u8, &expected, &computeHashSequence(&builder, SIGHASH_ALL));
    _ = try std.fmt.hexToBytes(&expected, "863ef3e1a92afbfdb97f31ad0fc7683ee943e9abcf2501590ff8f6551f47e5e5");
    try std.testing.expectEqualSlices(u8, &expected, &computeHashOutputs(&builder, SIGHASH_ALL, 1));

    var privkey: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&privkey, "619c335025c7f4012e556c2a58b2506e30b8511b53ade95ea316fd8c3286feb9");

    // Published sigHash for input 1.
    const sighash = try computeSighashBip143(&builder, 1, &privkey, SIGHASH_ALL);
    _ = try std.fmt.hexToBytes(&expected, "c37af31116d1b27caf68aae9e3ac82f1477929014d5b917657d0eb49478cb670");
    try std.testing.expectEqualSlices(u8, &expected, &sighash);

    // Published compressed public key for the spec private key.
    var expected_pub: [33]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected_pub, "025476c2e83188368da1ff3e292e7acafcdb3566bb0ad253f62fc70f07aeee6357");
    const pubkey = try derivePublicKey(&privkey);
    try std.testing.expectEqualSlices(u8, &expected_pub, &pubkey);

    // The published signature itself (Bitcoin Core: RFC 6979 nonce, low-S, DER, then the
    // SIGHASH_ALL byte). Before signHash implemented RFC 6979 this could not be asserted.
    const sig_compact = try signHash(&sighash, &privkey);
    var der: [72]u8 = undefined;
    const der_len = try signatureToDer(&sig_compact, &der);
    var expected_der: [70]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected_der, "304402203609e17b84f6a7d30c80bfa610b5b4542f32a8a0d5447a12fb1366d7f01cc44a0220573a954c4518331561406f90300e8f3358f51928d43c212a8caed02de67eebee");
    try std.testing.expectEqualSlices(u8, &expected_der, der[0..der_len]);

    // Consensus semantics, independently of the nonce.
    const Ecdsa = crypto.sign.ecdsa.Ecdsa(Secp256k1, Sha256);
    const sig = Ecdsa.Signature.fromBytes(sig_compact);
    const pk = try Ecdsa.PublicKey.fromSec1(&pubkey);
    // What Bitcoin nodes compute: ECDSA over the raw digest. MUST pass.
    try sig.verifyPrehashed(sighash, pk);
    // Triple-hash semantics (digest re-hashed before signing) MUST NOT hold —
    // if this verifies, signHash is signing SHA256(sighash) and every
    // signature it emits is consensus-invalid.
    try std.testing.expectError(error.SignatureVerificationFailed, sig.verify(&sighash, pk));
}

test "serializeSignedTransaction: the exact size fits, one byte less is refused, nothing is written past the buffer" {
    // Three inputs spendable by the BIP-143 "Native P2WPKH" key (its hash160 is 1d0f172a...)
    // and outputs of every script size the builder emits.
    var privkey: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&privkey, "619c335025c7f4012e556c2a58b2506e30b8511b53ade95ea316fd8c3286feb9");
    var pkh: [20]u8 = undefined;
    _ = try std.fmt.hexToBytes(&pkh, "1d0f172a0ecb48aee1be1f2687d2963ae33f71a1");

    var builder = TxBuilder.init();
    for (0..3) |i| {
        try builder.addInput(.{ .txid = @splat(@intCast(i + 1)), .vout = @intCast(i), .value = 100_000, .pubkey_hash = pkh, .derivation_index = 0 });
    }
    const h20: [20]u8 = @splat(0x33);
    const x32: [32]u8 = @splat(0x44);
    try builder.addP2wpkhOutput(10_000, &h20);
    try builder.addP2pkhOutput(10_000, &h20);
    try builder.addP2trOutput(10_000, &x32);
    try builder.addOpReturnOutput(&@as([80]u8, @splat(0x55)));
    const keys = [_][32]u8{privkey};

    var buf: [4096]u8 = @splat(0xAA);
    const need = try signTransaction(&builder, &keys, &buf);

    for ([_]usize{ 0, 99, 100, need / 2, need - 1 }) |cap| {
        @memset(&buf, 0xAA);
        try std.testing.expectError(TxBuilderError.BufferTooSmall, signTransaction(&builder, &keys, buf[0..cap]));
        for (buf[cap..]) |b| try std.testing.expectEqual(@as(u8, 0xAA), b);
    }
    @memset(&buf, 0xAA);
    try std.testing.expectEqual(need, try signTransaction(&builder, &keys, buf[0..need]));
    for (buf[need..]) |b| try std.testing.expectEqual(@as(u8, 0xAA), b);
}

test "computeSighashBip143 and signTransaction refuse a key whose hash160 is not the input's pubkey_hash" {
    var owner: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&owner, "619c335025c7f4012e556c2a58b2506e30b8511b53ade95ea316fd8c3286feb9");
    var pkh: [20]u8 = undefined;
    _ = try std.fmt.hexToBytes(&pkh, "1d0f172a0ecb48aee1be1f2687d2963ae33f71a1");
    var builder = TxBuilder.init();
    try builder.addInput(.{ .txid = @splat(0x01), .vout = 0, .value = 100_000, .pubkey_hash = pkh, .derivation_index = 0 });
    try builder.addP2wpkhOutput(90_000, &@as([20]u8, @splat(0x03)));

    // A valid key that does not own the input: its signature could never satisfy the
    // scriptPubKey, so a transaction signed with it is one every node rejects.
    try std.testing.expectError(error.KeyDoesNotMatchInput, computeSighashBip143(&builder, 0, &TEST_PRIVKEY, SIGHASH_ALL));
    var buf: [512]u8 = undefined;
    try std.testing.expectError(error.KeyDoesNotMatchInput, signTransaction(&builder, &[_][32]u8{TEST_PRIVKEY}, &buf));
    _ = try computeSighashBip143(&builder, 0, &owner, SIGHASH_ALL);
    _ = try signTransaction(&builder, &[_][32]u8{owner}, &buf);
}

test "signHash returns low-S signatures that still verify" {
    const half_order = [32]u8{
        0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0x5D, 0x57, 0x6E, 0x73, 0x57, 0xA4, 0x50, 0x1D, 0xDF, 0xE9, 0x2F, 0x46, 0x68, 0x1B, 0x20, 0xA0,
    };
    var key: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&key, "619c335025c7f4012e556c2a58b2506e30b8511b53ade95ea316fd8c3286feb9");
    const Ecdsa = crypto.sign.ecdsa.Ecdsa(Secp256k1, Sha256);
    const pk = try Ecdsa.PublicKey.fromSec1(&(try derivePublicKey(&key)));
    // RFC 6979 is deterministic, so these 64 digests always give the same signatures; about
    // half of the raw s values are above n/2.
    for (0..64) |i| {
        var digest: [32]u8 = undefined;
        Sha256.hash(&[_]u8{@intCast(i)}, &digest, .{});
        const sig = try signHash(&digest, &key);
        try std.testing.expect(std.mem.order(u8, sig[32..64], &half_order) != .gt);
        try Ecdsa.Signature.fromBytes(sig).verifyPrehashed(digest, pk);
    }
}

test "SpendableUtxo default sequence is DEFAULT_SEQUENCE" {
    // Callers (e.g. the FFI shim) that construct SpendableUtxo without an
    // explicit `sequence` field must get the BIP125-RBF default. This preserves
    // existing behavior for the unchanged FFI surface.
    const u = SpendableUtxo{
        .txid = @splat(0),
        .vout = 0,
        .value = 0,
        .pubkey_hash = @splat(0),
        .derivation_index = 0,
    };
    try std.testing.expectEqual(DEFAULT_SEQUENCE, u.sequence);
}

test "a builder that was copied signs the outputs it was given" {
    const original = try std.testing.allocator.create(TxBuilder);
    original.* = try buildVariantBuilder();
    const copy = original.*;
    @memset(std.mem.asBytes(original), 0xee);
    std.testing.allocator.destroy(original);

    var out: [1000]u8 = undefined;
    const len = try signTransaction(&copy, &.{ TEST_PRIVKEY, TEST_PRIVKEY }, &out);
    for ([_]u8{ 0xc3, 0xd4 }) |fill| {
        const script = [_]u8{ 0x00, 0x14 } ++ @as([20]u8, @splat(fill));
        try std.testing.expect(std.mem.indexOf(u8, out[0..len], &script) != null);
    }
}

test "estimateVsize is the size with the longest signatures" {
    const transaction = @import("transaction.zig");
    const allocator = std.testing.allocator;
    const owner = hash160(&(try derivePublicKey(&TEST_PRIVKEY)));
    const out = try allocator.alloc(u8, MAX_TX_SIZE);
    defer allocator.free(out);
    // 253 is where a count takes three bytes.
    for ([_]usize{ 1, 2, 3, 4, 100, 252, 253, 256 }) |inputs| for ([_]usize{ 1, 2, 253 }) |outputs| {
        const builder = try allocator.create(TxBuilder);
        defer allocator.destroy(builder);
        builder.* = TxBuilder.init();
        for (0..inputs) |i| try builder.addInput(.{
            .txid = @splat(1),
            .vout = @intCast(i),
            .value = 1_000_000,
            .pubkey_hash = owner,
            .derivation_index = 0,
        });
        for (0..outputs) |i| switch (i % 3) {
            0 => try builder.addP2trOutput(600, &@as([32]u8, @splat(2))),
            1 => try builder.addP2pkhOutput(600, &@as([20]u8, @splat(3))),
            else => try builder.addOpReturnOutput(&@as([80]u8, @splat(4))),
        };
        var signed: [TxBuilder.MAX_INPUTS]SignedInput = undefined;
        for (signed[0..inputs]) |*s| s.* = .{ .signature = @splat(7), .sig_len = 72, .pubkey = @splat(2) };
        const len = try serializeSignedTransaction(builder, signed[0..inputs], out);
        const tx = try transaction.parseTransaction(allocator, out[0..len]);
        defer transaction.freeTransaction(allocator, &tx);
        try std.testing.expectEqual(tx.vsize, builder.estimateVsize());
    };
}

test "a private key outside 1...n-1 has no public key" {
    // SEC 2 section 2.4.1: the order n of secp256k1.
    var key: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&key, "fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364140");
    _ = try derivePublicKey(&key); // n - 1
    for ([_]u8{ 0x41, 0x42, 0xff }) |last| {
        key[31] = last;
        try std.testing.expectError(error.InvalidPrivateKey, derivePublicKey(&key));
        try std.testing.expectError(error.InvalidPrivateKey, signHash(&@as([32]u8, @splat(1)), &key));
    }
    try std.testing.expectError(error.InvalidPrivateKey, derivePublicKey(&@as([32]u8, @splat(0))));
}

test "sums that do not fit in 64 bits are not signed" {
    var out: [1000]u8 = undefined;
    var builder = try buildVariantBuilder();
    builder.inputs[0].value = std.math.maxInt(u64);
    try std.testing.expectError(error.InsufficientFunds, signTransaction(&builder, &.{ TEST_PRIVKEY, TEST_PRIVKEY }, &out));
    builder.outputs[0].value = std.math.maxInt(u64);
    try std.testing.expectError(error.InsufficientFunds, signTransaction(&builder, &.{ TEST_PRIVKEY, TEST_PRIVKEY }, &out));
    builder = try buildVariantBuilder();
    builder.outputs[0].value = std.math.maxInt(u64);
    try std.testing.expectError(error.InsufficientFunds, signTransaction(&builder, &.{ TEST_PRIVKEY, TEST_PRIVKEY }, &out));
}

test "output scripts and the dust limit" {
    var builder = TxBuilder.init();
    // BIP-86, first receiving address: the output key and its scriptPubKey.
    var script: [34]u8 = undefined;
    _ = try std.fmt.hexToBytes(&script, "5120a60869f0dbcf1dc659c9cecbaf8050135ea9e8cdc487053f1dc6880949dc684c");
    try std.testing.expectError(error.OutputBelowDust, builder.addP2trOutput(545, script[2..]));
    try std.testing.expectError(error.OutputBelowDust, builder.addP2wpkhOutput(545, script[2..22]));
    try std.testing.expectError(error.OutputBelowDust, builder.addP2pkhOutput(545, script[2..22]));
    try std.testing.expectEqual(@as(usize, 0), builder.output_count);
    try builder.addP2trOutput(546, script[2..]);
    try std.testing.expectEqualSlices(u8, &script, builder.outputs[0].scriptPubkey());

    // Opcodes 1 to 75 push that many bytes; OP_PUSHDATA1 (76) takes the length from the next one.
    const data: [81]u8 = @splat(0xab);
    try builder.addOpReturnOutput(data[0..75]);
    try std.testing.expectEqualSlices(u8, &([_]u8{ 0x6a, 75 } ++ data[0..75].*), builder.outputs[1].scriptPubkey());
    try builder.addOpReturnOutput(data[0..76]);
    try std.testing.expectEqualSlices(u8, &([_]u8{ 0x6a, 76, 76 } ++ data[0..76].*), builder.outputs[2].scriptPubkey());
    try builder.addOpReturnOutput(data[0..80]);
    try std.testing.expectError(error.BufferTooSmall, builder.addOpReturnOutput(&data));
}
