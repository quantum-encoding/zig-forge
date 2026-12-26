const std = @import("std");
const crypto = std.crypto;
const Sha256 = crypto.hash.sha2.Sha256;

// =============================================================================
// SPV (Simplified Payment Verification) Implementation
// =============================================================================
//
// This module implements Bitcoin SPV verification as described in the
// Bitcoin whitepaper Section 8. It allows verification that a transaction
// is included in a block without downloading the entire blockchain.
//
// Key Operations:
// 1. Merkle Proof Verification - Prove tx inclusion in block
// 2. Block Header Validation - Verify header chain linkage
// 3. Proof of Work Verification - Validate difficulty target
//
// =============================================================================

/// Standard Hash Size for Bitcoin
pub const HASH_SIZE = 32;
pub const Hash = [HASH_SIZE]u8;

/// Maximum depth of Merkle tree (2^32 transactions)
pub const MAX_MERKLE_DEPTH = 32;

// =============================================================================
// CORE CRYPTOGRAPHIC PRIMITIVES
// =============================================================================

/// Performs the standard Double SHA-256 hash: SHA256(SHA256(data))
/// This is used throughout Bitcoin for block hashes, tx hashes, and Merkle nodes.
pub fn hashDoubleSha256(data: []const u8) Hash {
    var round1: Hash = undefined;
    var round2: Hash = undefined;

    Sha256.hash(data, &round1, .{});
    Sha256.hash(&round1, &round2, .{});
    return round2;
}

/// Concatenates two hashes and performs Double SHA-256
/// Used for computing Merkle tree internal nodes
pub fn hashPair(left: Hash, right: Hash) Hash {
    var buffer: [64]u8 = undefined;
    @memcpy(buffer[0..32], &left);
    @memcpy(buffer[32..64], &right);
    return hashDoubleSha256(&buffer);
}

/// Reverse a hash in-place (for display format conversion)
/// Bitcoin displays hashes in big-endian but stores in little-endian
pub fn reverseHash(hash: *Hash) void {
    var i: usize = 0;
    while (i < HASH_SIZE / 2) : (i += 1) {
        const tmp = hash[i];
        hash[i] = hash[HASH_SIZE - 1 - i];
        hash[HASH_SIZE - 1 - i] = tmp;
    }
}

// =============================================================================
// DATA STRUCTURES
// =============================================================================

/// Bitcoin Block Header (80 bytes)
/// All multi-byte fields are little-endian in serialized form
pub const BlockHeader = struct {
    /// Block version (currently 0x20000000 for most blocks)
    version: i32,
    /// Hash of the previous block header
    prev_block_hash: Hash,
    /// Root of the Merkle tree of transactions
    merkle_root: Hash,
    /// Unix timestamp (seconds since epoch)
    timestamp: u32,
    /// Compact difficulty target (nBits)
    bits: u32,
    /// Nonce used to achieve required difficulty
    nonce: u32,

    /// Serialize the header to 80 bytes for hashing
    pub fn serialize(self: BlockHeader) [80]u8 {
        var buf: [80]u8 = undefined;
        std.mem.writeInt(i32, buf[0..4], self.version, .little);
        @memcpy(buf[4..36], &self.prev_block_hash);
        @memcpy(buf[36..68], &self.merkle_root);
        std.mem.writeInt(u32, buf[68..72], self.timestamp, .little);
        std.mem.writeInt(u32, buf[72..76], self.bits, .little);
        std.mem.writeInt(u32, buf[76..80], self.nonce, .little);
        return buf;
    }

    /// Deserialize 80 bytes into a BlockHeader
    pub fn deserialize(data: *const [80]u8) BlockHeader {
        return BlockHeader{
            .version = std.mem.readInt(i32, data[0..4], .little),
            .prev_block_hash = data[4..36].*,
            .merkle_root = data[36..68].*,
            .timestamp = std.mem.readInt(u32, data[68..72], .little),
            .bits = std.mem.readInt(u32, data[72..76], .little),
            .nonce = std.mem.readInt(u32, data[76..80], .little),
        };
    }

    /// Calculate the hash of this block (Block ID)
    /// Returns hash in internal byte order (little-endian)
    pub fn getHash(self: BlockHeader) Hash {
        const bytes = self.serialize();
        return hashDoubleSha256(&bytes);
    }

    /// Calculate block hash and return in display format (big-endian)
    pub fn getHashDisplay(self: BlockHeader) Hash {
        var hash = self.getHash();
        reverseHash(&hash);
        return hash;
    }
};

/// Merkle Proof for SPV verification
///
/// `tx_count` is REQUIRED to defeat CVE-2017-12842 (and related variants), and only as good
/// as its source: whoever chooses it chooses the depth. The reason:
/// without binding the proof to the block's actual transaction count, an
/// attacker can craft a proof whose depth/index happen to validate under an
/// alternate tree interpretation (e.g. by presenting an internal merkle node
/// as a "transaction" in a block whose leaf-duplication structure makes the
/// proof shape ambiguous). With `tx_count` we enforce
///   index < tx_count  AND  hashes.len == ceil(log2(tx_count))
/// which pins the proof to a single, well-defined tree position.
pub const MerkleProof = struct {
    /// The sibling hashes forming the path from the leaf to the root.
    /// `hashes[0]` is the sibling at the leaf level; `hashes[len-1]` is the
    /// sibling at the level just below the root.
    hashes: []const Hash,
    /// Zero-based index of the transaction within the block.
    index: u32,
    /// Total number of transactions in the block. MUST be non-zero. The proof
    /// is rejected unless `index < tx_count` and the proof length matches the
    /// depth implied by `tx_count`.
    tx_count: u32,
};

/// Compute the merkle-tree depth required for a block of `tx_count` txs.
/// For a single-tx block the depth is 0 (root == leaf). Otherwise it is
/// `ceil(log2(tx_count))`.
pub fn requiredMerkleDepth(tx_count: u32) u32 {
    if (tx_count <= 1) return 0;
    return std.math.log2_int_ceil(u32, tx_count);
}

// =============================================================================
// PROOF OF WORK VERIFICATION
// =============================================================================

/// Decode compact "bits" format to 256-bit target
/// Format: 0xEEMMMMMM where EE is exponent, MMMMMM is mantissa.
/// Numerically: target = mantissa * 256^(exponent - 3).
///
/// The result is stored little-endian (target[0] is the least-significant byte,
/// matching compareHash's iteration order). For bits=0x1b0404cb (real Bitcoin
/// block 32256) the target bytes are target[24]=0xcb, target[25]=0x04,
/// target[26]=0x04 — i.e. the mantissa's LSB sits at the lowest byte index of
/// the mantissa block, not the highest.
///
/// Returns the zero target (which will reject every block in PoW comparison)
/// for invalid encodings: the "negative" bit set, exponent out of range, or a
/// zero mantissa.
pub fn decodeCompactTarget(bits: u32) Hash {
    var target: Hash = @splat(0);

    const exponent = @as(u8, @truncate(bits >> 24));
    const mantissa = bits & 0x007fffff;
    const negative = (bits & 0x00800000) != 0;

    // Reject negative-bit, zero-mantissa, and overflow per Bitcoin Core's
    // arith_uint256::SetCompact rules: a target that does not fit in 256 bits
    // is invalid.
    if (negative) return target;
    if (mantissa == 0) return target;
    if (exponent > 34) return target;
    if (exponent > 33 and mantissa > 0xff) return target;
    if (exponent > 32 and mantissa > 0xffff) return target;

    if (exponent <= 3) {
        // Mantissa is shifted right by (3 - exponent) bytes, placing the result
        // at the low end of target.
        const shift_bytes: u5 = @intCast(3 - exponent);
        const shifted: u32 = mantissa >> (8 * @as(u5, shift_bytes));
        target[0] = @truncate(shifted & 0xff);
        if (shift_bytes < 3) target[1] = @truncate((shifted >> 8) & 0xff);
        if (shift_bytes < 2) target[2] = @truncate((shifted >> 16) & 0xff);
    } else {
        // Mantissa occupies bytes [byte_pos, byte_pos+2] with byte_pos holding
        // the mantissa's least-significant byte (little-endian byte order).
        const byte_pos: usize = exponent - 3;
        if (byte_pos < 32) {
            target[byte_pos] = @truncate(mantissa & 0xff);
        }
        if (byte_pos + 1 < 32) {
            target[byte_pos + 1] = @truncate((mantissa >> 8) & 0xff);
        }
        if (byte_pos + 2 < 32) {
            target[byte_pos + 2] = @truncate((mantissa >> 16) & 0xff);
        }
    }

    return target;
}

/// Compare two 256-bit numbers (as little-endian byte arrays)
/// Returns: -1 if a < b, 0 if a == b, 1 if a > b
pub fn compareHash(a: Hash, b: Hash) i32 {
    // Compare from most significant byte (end of array for little-endian)
    var i: usize = 31;
    while (true) : (i -= 1) {
        if (a[i] < b[i]) return -1;
        if (a[i] > b[i]) return 1;
        if (i == 0) break;
    }
    return 0;
}

/// Bitcoin mainnet `powLimit` (Bitcoin Core src/kernel/chainparams.cpp, CMainParams):
/// 0x00000000ffffffffffffffffffffffffffffffffffffffffffffffffffffffff, the easiest target
/// the chain ever allows (difficulty 1 is its compact form 0x1d00ffff). Stored little-endian
/// like every `Hash` here: the 28 low bytes are 0xff, the 4 high bytes 0.
pub const POW_LIMIT: Hash = @as([28]u8, @splat(0xff)) ++ @as([4]u8, @splat(0));

/// Bitcoin Core's CheckProofOfWork (src/pow.cpp), for a hash already computed.
///
/// The target is invalid when its compact encoding is negative, zero or overflows 256
/// bits (decodeCompactTarget returns the zero target for all three), and when it is
/// easier than powLimit: a header whose nBits names a target above the chain's minimum
/// difficulty used to verify with any hash, including the all-zero one (crypto test
/// campaign 2026-10-11, finding #12 / track A A-1, nBits 0x2100ffff). A consumer that
/// trusts verify_pow without checking nBits against the expected retarget would have
/// accepted a trivially mined header chain.
pub fn checkProofOfWork(hash: Hash, bits: u32) bool {
    const target = decodeCompactTarget(bits);

    // Zero target: negative, zero-mantissa or overflowing nBits (and nBits 0 itself).
    // Checked explicitly so an all-zero hash cannot satisfy `hash <= 0`.
    if (std.mem.allEqual(u8, &target, 0)) return false;

    // Target above powLimit: easier than the chain allows.
    if (compareHash(target, POW_LIMIT) > 0) return false;

    // Hash must be <= target for valid PoW
    return compareHash(hash, target) <= 0;
}

/// Verify that a block header's hash meets its own difficulty target and that the
/// target is one Bitcoin mainnet allows (see checkProofOfWork).
pub fn verifyProofOfWork(header: BlockHeader) bool {
    return checkProofOfWork(header.getHash(), header.bits);
}

/// Calculate the difficulty from compact bits
/// Difficulty = max_target / current_target
/// Returns difficulty as a u64 (truncated for simplicity), and 0 for a target mainnet refuses:
/// an invalid encoding (decoded as the zero target) or one easier than powLimit. The zero
/// target has 248 leading zero bits and would otherwise read as the maximum difficulty, so a
/// header chain summed without PoW checks gained the most work from the worst headers.
pub fn calculateDifficulty(bits: u32) u64 {
    // The all-zero hash meets every valid target, so this is "is the target valid".
    if (!checkProofOfWork(@splat(0), bits)) return 0;
    const target = decodeCompactTarget(bits);

    // Max target for difficulty 1 (0x1d00ffff)
    const max_bits: u32 = 0x1d00ffff;
    const max_target = decodeCompactTarget(max_bits);

    // Simple difficulty calculation - count leading zeros difference
    // This is an approximation; full calculation requires big integer division
    var target_zeros: u32 = 0;
    var max_zeros: u32 = 0;

    var i: usize = 31;
    while (i > 0) : (i -= 1) {
        if (target[i] == 0) {
            target_zeros += 8;
        } else {
            target_zeros += @clz(target[i]);
            break;
        }
    }

    i = 31;
    while (i > 0) : (i -= 1) {
        if (max_target[i] == 0) {
            max_zeros += 8;
        } else {
            max_zeros += @clz(max_target[i]);
            break;
        }
    }

    // Approximate difficulty as 2^(target_zeros - max_zeros)
    if (target_zeros > max_zeros) {
        const shift = target_zeros - max_zeros;
        if (shift >= 64) return std.math.maxInt(u64);
        return @as(u64, 1) << @intCast(shift);
    }
    return 1;
}

// =============================================================================
// VERIFICATION LOGIC
// =============================================================================

/// SPV Verification Errors
pub const SpvError = error{
    /// Block header doesn't link to expected previous block
    BrokenChain,
    /// Transaction not found in Merkle tree
    InvalidMerkleProof,
    /// Block hash doesn't meet difficulty target
    InsufficientWork,
    /// Merkle proof depth exceeds maximum
    ProofTooDeep,
    /// Invalid block header data
    InvalidHeader,
    /// Timestamp validation failed
    InvalidTimestamp,
};

/// Verify that a transaction hash is part of the Merkle tree.
///
/// The proof is rejected unless it is pinned to the claimed block's transaction
/// count: `proof.index` must be in range, and `proof.hashes.len` must equal the
/// depth implied by `proof.tx_count`. This prevents the CVE-2017-12842 family of
/// attacks where a crafted proof presents an internal merkle node as a leaf.
///
/// The proof must also have the shape Bitcoin builds: at every level, a node that is the
/// last of an odd-width level is paired with itself (its sibling must equal it), and a node
/// with a real partner must differ from it. Two distinct subtrees never hash equal, so an
/// equal pair is the duplicated-tail mutation of CVE-2012-2459, which Bitcoin Core flags as
/// mutated; and a distinct sibling for a self-paired node proves membership in some other,
/// larger tree than the `tx_count` claimed.
///
/// Edge case: when `tx_count == 1`, the root IS the transaction's hash and the
/// proof must contain zero sibling hashes.
pub fn verifyMerkleProof(tx_hash: Hash, root: Hash, proof: MerkleProof) bool {
    // (1) tx_count must be set and the index must address a real leaf.
    if (proof.tx_count == 0) return false;
    if (proof.index >= proof.tx_count) return false;

    // (2) The proof length must exactly equal the merkle depth for this block.
    //     Allowing any shorter or longer path lets an attacker re-interpret an
    //     internal node as a leaf.
    const expected_depth = requiredMerkleDepth(proof.tx_count);
    if (expected_depth > MAX_MERKLE_DEPTH) return false;
    if (proof.hashes.len != expected_depth) return false;

    // (3) Single-tx block: the root is the tx itself.
    if (expected_depth == 0) {
        return std.mem.eql(u8, &tx_hash, &root);
    }

    var current_hash = tx_hash;
    var current_index = proof.index;
    // Nodes on the current level of the tree.
    var width: u32 = proof.tx_count;

    for (proof.hashes) |proof_element| {
        const self_paired = (current_index ^ 1) >= width;
        if (std.mem.eql(u8, &proof_element, &current_hash) != self_paired) return false;
        // If current index is even, we're on the LEFT, proof element is RIGHT
        // If current index is odd, we're on the RIGHT, proof element is LEFT
        if ((current_index & 1) == 0) {
            current_hash = hashPair(current_hash, proof_element);
        } else {
            current_hash = hashPair(proof_element, current_hash);
        }
        // Move up the tree
        current_index >>= 1;
        width = width / 2 + (width & 1);
    }

    return std.mem.eql(u8, &current_hash, &root);
}

/// Verify that a block header correctly links to the previous block
pub fn verifyHeaderLinkage(current: BlockHeader, prev_header_hash: Hash) SpvError!void {
    if (!std.mem.eql(u8, &current.prev_block_hash, &prev_header_hash)) {
        return SpvError.BrokenChain;
    }
}

/// Verify block header with proof of work check
pub fn verifyHeader(header: BlockHeader, prev_header_hash: Hash) SpvError!void {
    // 1. Verify linkage to previous block
    try verifyHeaderLinkage(header, prev_header_hash);

    // 2. Verify proof of work
    if (!verifyProofOfWork(header)) {
        return SpvError.InsufficientWork;
    }
}

/// Full SPV Payment Verification
/// Verifies that a transaction is included in a valid block
pub fn verifyPayment(
    tx_hash: Hash,
    proof: MerkleProof,
    header: BlockHeader,
    trusted_prev_hash: Hash,
    check_pow: bool,
) SpvError!void {
    // A. Verify the header belongs to the chain we trust
    try verifyHeaderLinkage(header, trusted_prev_hash);

    // B. Optionally verify proof of work
    if (check_pow and !verifyProofOfWork(header)) {
        return SpvError.InsufficientWork;
    }

    // C. Verify the transaction exists within that header's Merkle Root
    if (!verifyMerkleProof(tx_hash, header.merkle_root, proof)) {
        return SpvError.InvalidMerkleProof;
    }
}

/// Verify a chain of block headers
/// Returns the cumulative work (sum of difficulties) if valid
pub fn verifyHeaderChain(headers: []const BlockHeader, genesis_hash: Hash, check_pow: bool) SpvError!u64 {
    if (headers.len == 0) return 0;

    var prev_hash = genesis_hash;
    var cumulative_work: u64 = 0;

    for (headers) |header| {
        // Verify linkage
        try verifyHeaderLinkage(header, prev_hash);

        // Verify PoW if requested
        if (check_pow and !verifyProofOfWork(header)) {
            return SpvError.InsufficientWork;
        }

        // Accumulate work
        cumulative_work +|= calculateDifficulty(header.bits);

        // Update previous hash for next iteration
        prev_hash = header.getHash();
    }

    return cumulative_work;
}

// =============================================================================
// TESTS
// =============================================================================

test "Double SHA-256" {
    const data = "hello";
    const hash = hashDoubleSha256(data);

    // Verify it's not all zeros
    var all_zero = true;
    for (hash) |b| {
        if (b != 0) {
            all_zero = false;
            break;
        }
    }
    try std.testing.expect(!all_zero);
}

test "Hash Pair" {
    const left: [32]u8 = @splat(0xAA);
    const right: [32]u8 = @splat(0xBB);

    const result = hashPair(left, right);

    // Result should be different from inputs
    try std.testing.expect(!std.mem.eql(u8, &result, &left));
    try std.testing.expect(!std.mem.eql(u8, &result, &right));
}

test "Block Header Serialization Roundtrip" {
    const header = BlockHeader{
        .version = 0x20000000,
        .prev_block_hash = @splat(0x11),
        .merkle_root = @splat(0x22),
        .timestamp = 1600000000,
        .bits = 0x1d00ffff,
        .nonce = 12345,
    };

    const serialized = header.serialize();
    const deserialized = BlockHeader.deserialize(&serialized);

    try std.testing.expectEqual(header.version, deserialized.version);
    try std.testing.expectEqual(header.timestamp, deserialized.timestamp);
    try std.testing.expectEqual(header.bits, deserialized.bits);
    try std.testing.expectEqual(header.nonce, deserialized.nonce);
    try std.testing.expectEqualSlices(u8, &header.prev_block_hash, &deserialized.prev_block_hash);
    try std.testing.expectEqualSlices(u8, &header.merkle_root, &deserialized.merkle_root);
}

test "Merkle Proof Verification - Valid" {
    // Build a simple Merkle tree of 4 transactions where our TX is at index 0:
    //       Root
    //      /    \
    //     H1    H2
    //    / \
    //  TX  PA
    const tx_hash = hashDoubleSha256("Transaction Data");
    const sibling_a = hashDoubleSha256("Sibling A");
    const sibling_b = hashDoubleSha256("Sibling B");

    // Calculate expected root
    const h1 = hashPair(tx_hash, sibling_a);
    const root = hashPair(h1, sibling_b);

    const proof_hashes = [_]Hash{ sibling_a, sibling_b };
    const proof = MerkleProof{
        .hashes = &proof_hashes,
        .index = 0, // TX is at index 0 (leftmost)
        .tx_count = 4, // depth 2
    };

    try std.testing.expect(verifyMerkleProof(tx_hash, root, proof));
}

test "Merkle Proof Verification - Invalid" {
    const tx_hash: [32]u8 = @splat(1);
    const root: [32]u8 = @splat(2);
    const fake_hashes = [_]Hash{@as([32]u8, @splat(3))};

    const proof = MerkleProof{
        .hashes = &fake_hashes,
        .index = 0,
        .tx_count = 2,
    };

    try std.testing.expect(!verifyMerkleProof(tx_hash, root, proof));
}

test "Merkle Proof - Right Child" {
    // TX at index 1 (right child) of a 2-tx block.
    const tx_hash = hashDoubleSha256("Right Transaction");
    const sibling = hashDoubleSha256("Left Sibling");

    // For index 1, sibling is on LEFT
    const root = hashPair(sibling, tx_hash);

    const proof_hashes = [_]Hash{sibling};
    const proof = MerkleProof{
        .hashes = &proof_hashes,
        .index = 1, // TX is right child
        .tx_count = 2, // depth 1
    };

    try std.testing.expect(verifyMerkleProof(tx_hash, root, proof));
}

test "Merkle Proof - single-tx block" {
    // For a block with one transaction, the merkle root is the tx hash itself
    // and the proof carries zero sibling hashes.
    const tx_hash = hashDoubleSha256("Lone Transaction");

    const proof_hashes = [_]Hash{};
    const proof = MerkleProof{
        .hashes = &proof_hashes,
        .index = 0,
        .tx_count = 1,
    };

    try std.testing.expect(verifyMerkleProof(tx_hash, tx_hash, proof));

    // A non-empty proof for a single-tx block must be rejected.
    const stray = [_]Hash{@as([32]u8, @splat(0xff))};
    const bogus = MerkleProof{
        .hashes = &stray,
        .index = 0,
        .tx_count = 1,
    };
    try std.testing.expect(!verifyMerkleProof(tx_hash, tx_hash, bogus));
}

test "Merkle Proof - reject index >= tx_count" {
    // An out-of-range index must be rejected even
    // when the proof's hash path would otherwise produce the right root.
    const tx_hash = hashDoubleSha256("anything");
    const sibling = hashDoubleSha256("sibling");
    const root = hashPair(sibling, tx_hash);

    const proof_hashes = [_]Hash{sibling};
    const proof = MerkleProof{
        .hashes = &proof_hashes,
        .index = 1,
        .tx_count = 1, // index 1 is outside a 1-tx block
    };
    try std.testing.expect(!verifyMerkleProof(tx_hash, root, proof));
}

test "Merkle Proof - reject zero tx_count" {
    const tx_hash: [32]u8 = @splat(0x42);
    const proof_hashes = [_]Hash{};
    const proof = MerkleProof{
        .hashes = &proof_hashes,
        .index = 0,
        .tx_count = 0,
    };
    try std.testing.expect(!verifyMerkleProof(tx_hash, tx_hash, proof));
}

test "Merkle Proof - reject mismatched proof depth (CVE-2017-12842)" {
    // Construct a tree of 4 leaves, then try to validate the leaf as if it
    // belonged to a 2-tx block (depth 1 instead of 2). A depth-1 proof that
    // happens to produce a 32-byte digest matching some root would otherwise
    // slip through; enforcing exact depth pins the proof to one block shape.
    const tx_hash = hashDoubleSha256("tx0");
    const sibling_a = hashDoubleSha256("sibling A");
    const sibling_b = hashDoubleSha256("sibling B");

    const h1 = hashPair(tx_hash, sibling_a);
    const root = hashPair(h1, sibling_b);

    // A correct depth-2 proof verifies for a 4-tx block.
    {
        const full = [_]Hash{ sibling_a, sibling_b };
        const proof = MerkleProof{ .hashes = &full, .index = 0, .tx_count = 4 };
        try std.testing.expect(verifyMerkleProof(tx_hash, root, proof));
    }

    // The same proof must NOT validate if the attacker claims tx_count = 2
    // (depth 1) — the depth check rejects it.
    {
        const truncated = [_]Hash{sibling_a};
        const proof = MerkleProof{ .hashes = &truncated, .index = 0, .tx_count = 2 };
        try std.testing.expect(!verifyMerkleProof(tx_hash, root, proof));
    }

    // And claiming a deeper tree than the proof supports is also rejected.
    {
        const full = [_]Hash{ sibling_a, sibling_b };
        const proof = MerkleProof{ .hashes = &full, .index = 0, .tx_count = 5 }; // depth 3
        try std.testing.expect(!verifyMerkleProof(tx_hash, root, proof));
    }
}

test "requiredMerkleDepth" {
    try std.testing.expectEqual(@as(u32, 0), requiredMerkleDepth(0));
    try std.testing.expectEqual(@as(u32, 0), requiredMerkleDepth(1));
    try std.testing.expectEqual(@as(u32, 1), requiredMerkleDepth(2));
    try std.testing.expectEqual(@as(u32, 2), requiredMerkleDepth(3));
    try std.testing.expectEqual(@as(u32, 2), requiredMerkleDepth(4));
    try std.testing.expectEqual(@as(u32, 3), requiredMerkleDepth(5));
    try std.testing.expectEqual(@as(u32, 3), requiredMerkleDepth(8));
    try std.testing.expectEqual(@as(u32, 4), requiredMerkleDepth(9));
    try std.testing.expectEqual(@as(u32, 4), requiredMerkleDepth(16));
    try std.testing.expectEqual(@as(u32, 5), requiredMerkleDepth(17));
}

test "Header Linkage - Valid" {
    const prev_hash: [32]u8 = @splat(0xAA);
    const header = BlockHeader{
        .version = 1,
        .prev_block_hash = prev_hash,
        .merkle_root = @splat(0),
        .timestamp = 0,
        .bits = 0x1d00ffff,
        .nonce = 0,
    };

    try verifyHeaderLinkage(header, prev_hash);
}

test "Header Linkage - Broken Chain" {
    const prev_hash: [32]u8 = @splat(0xAA);
    const wrong_hash: [32]u8 = @splat(0xBB);
    const header = BlockHeader{
        .version = 1,
        .prev_block_hash = wrong_hash,
        .merkle_root = @splat(0),
        .timestamp = 0,
        .bits = 0x1d00ffff,
        .nonce = 0,
    };

    try std.testing.expectError(SpvError.BrokenChain, verifyHeaderLinkage(header, prev_hash));
}

test "Compact Target Decode" {
    // Difficulty 1 target: 0x1d00ffff
    const target = decodeCompactTarget(0x1d00ffff);

    // Should have non-zero bytes
    var has_nonzero = false;
    for (target) |b| {
        if (b != 0) {
            has_nonzero = true;
            break;
        }
    }
    try std.testing.expect(has_nonzero);
}

test "Compact Target Decode - 0x1b0404cb mantissa byte order" {
    // Regression test for the H-1 audit finding: the mantissa bytes used to be
    // written in reversed order, putting the LSB at the highest mantissa-block
    // position. For bits = 0x1b0404cb the correct target has the top mantissa
    // byte (0x04) at target[26], NOT 0xcb.
    //
    // Numerically: target = 0x0404cb * 256^24
    //   = 0x04 * 256^26 + 0x04 * 256^25 + 0xcb * 256^24
    // In little-endian byte order (target[0] = LSB):
    //   target[24] = 0xcb, target[25] = 0x04, target[26] = 0x04.
    const target = decodeCompactTarget(0x1b0404cb);

    try std.testing.expectEqual(@as(u8, 0xcb), target[24]);
    try std.testing.expectEqual(@as(u8, 0x04), target[25]);
    try std.testing.expectEqual(@as(u8, 0x04), target[26]);

    // All other positions must be zero.
    for (target, 0..) |b, i| {
        if (i != 24 and i != 25 and i != 26) {
            try std.testing.expectEqual(@as(u8, 0), b);
        }
    }
}

test "Compact Target Decode - 0x1d00ffff exact bytes" {
    // Difficulty-1 target. Mantissa = 0x00ffff, exponent = 29, byte_pos = 26.
    // Correct little-endian layout:
    //   target[26] = 0xff (mantissa LSB), target[27] = 0xff, target[28] = 0x00.
    // (The old buggy code happened to produce the same bytes here because the
    //  top mantissa byte is 0x00 — which is why the original test passed.)
    const target = decodeCompactTarget(0x1d00ffff);

    try std.testing.expectEqual(@as(u8, 0xff), target[26]);
    try std.testing.expectEqual(@as(u8, 0xff), target[27]);
    try std.testing.expectEqual(@as(u8, 0x00), target[28]);
}

test "Compact Target Decode - negative bit rejected" {
    // 0x1d80ffff sets the "negative" bit (0x00800000). Bitcoin Core rejects
    // negative targets; we return zero so the PoW check rejects every header.
    const target = decodeCompactTarget(0x1d80ffff);
    for (target) |b| {
        try std.testing.expectEqual(@as(u8, 0), b);
    }
}

test "Compact Target Decode - zero mantissa rejected" {
    const target = decodeCompactTarget(0x1d000000);
    for (target) |b| {
        try std.testing.expectEqual(@as(u8, 0), b);
    }
}

test "Compact Target Decode - overflow rejected" {
    // Exponent 34 with mantissa > 0xff overflows 256 bits.
    const target = decodeCompactTarget(0x22000100);
    for (target) |b| {
        try std.testing.expectEqual(@as(u8, 0), b);
    }
}

test "Compact Target Decode - small exponent" {
    // Exponent = 3: mantissa sits in the low 3 bytes.
    // 0x03012345 → mantissa = 0x012345, exponent = 3.
    const target = decodeCompactTarget(0x03012345);
    try std.testing.expectEqual(@as(u8, 0x45), target[0]);
    try std.testing.expectEqual(@as(u8, 0x23), target[1]);
    try std.testing.expectEqual(@as(u8, 0x01), target[2]);
    for (target, 0..) |b, i| {
        if (i > 2) try std.testing.expectEqual(@as(u8, 0), b);
    }
}

test "SPV Full Verification" {
    // Build test data
    const tx_hash = hashDoubleSha256("Payment: 1 BTC");
    const sibling = hashDoubleSha256("Other TX");
    const merkle_root = hashPair(tx_hash, sibling);
    const prev_hash: [32]u8 = @splat(0x00);

    const header = BlockHeader{
        .version = 1,
        .prev_block_hash = prev_hash,
        .merkle_root = merkle_root,
        .timestamp = 1600000000,
        .bits = 0x1d00ffff,
        .nonce = 0,
    };

    const proof_hashes = [_]Hash{sibling};
    const proof = MerkleProof{
        .hashes = &proof_hashes,
        .index = 0,
        .tx_count = 2,
    };

    // Verify without PoW check (our test header won't have valid PoW)
    try verifyPayment(tx_hash, proof, header, prev_hash, false);
}

// ---------------------------------------------------------------------------
// Proof of work: anchored to Bitcoin Core src/test/pow_tests.cpp and the genesis block
// ---------------------------------------------------------------------------

/// A 256-bit value from its big-endian hex (how Bitcoin Core's SetHex reads it),
/// into this module's little-endian Hash. Decoded at compile time, so a typo in a
/// vector is a compile error, not a runtime one.
fn hashFromBigEndianHex(comptime hex: []const u8) Hash {
    return comptime blk: {
        @setEvalBranchQuota(10_000);
        if (hex.len != 64) @compileError("a 256-bit hex vector has 64 digits");
        var le: Hash = undefined;
        for (0..32) |i| {
            le[i] = std.fmt.parseInt(u8, hex[(31 - i) * 2 ..][0..2], 16) catch @compileError("not a hex vector: " ++ hex);
        }
        break :blk le;
    };
}

test "PoW anchor: the genesis block header hashes to its known id and satisfies its own nBits" {
    // Bitcoin block 0 (Bitcoin Core chainparams.cpp CreateGenesisBlock; any explorer):
    // version 1, no previous block, merkle root 4a5e1e4b..., time 1231006505, nBits
    // 0x1d00ffff, nonce 2083236893, hash 000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f.
    const header = BlockHeader{
        .version = 1,
        .prev_block_hash = @splat(0),
        .merkle_root = hashFromBigEndianHex("4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b"),
        .timestamp = 1231006505,
        .bits = 0x1d00ffff,
        .nonce = 2083236893,
    };
    const expected = hashFromBigEndianHex("000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f");
    try std.testing.expectEqualSlices(u8, &expected, &header.getHash());
    try std.testing.expect(verifyProofOfWork(header));
    try std.testing.expect(checkProofOfWork(expected, 0x1d00ffff));
}

test "PoW anchor: Bitcoin Core pow_tests CheckProofOfWork_test_* cases refuse as Core does" {
    const one = hashFromBigEndianHex("0000000000000000000000000000000000000000000000000000000000000001");

    // CheckProofOfWork_test_negative_target: nBits = powLimit.GetCompact(true) = 0x1d80ffff, hash 1.
    try std.testing.expect(!checkProofOfWork(one, 0x1d80ffff));

    // CheckProofOfWork_test_overflow_target: nBits = ~0x00800000 = 0xff7fffff, hash 1.
    try std.testing.expect(!checkProofOfWork(one, 0xff7fffff));

    // CheckProofOfWork_test_too_easy_target: nBits = (powLimit * 2).GetCompact() = 0x2101ffff, hash 1.
    try std.testing.expect(!checkProofOfWork(one, 0x2101ffff));

    // CheckProofOfWork_test_biger_hash_than_target: nBits = powLimit.GetCompact() = 0x1d00ffff,
    // hash = powLimit * 2 (mod 2^256) = ff..fe.
    const bigger = hashFromBigEndianHex("fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe");
    try std.testing.expect(!checkProofOfWork(bigger, 0x1d00ffff));

    // CheckProofOfWork_test_zero_target: nBits = arith_uint256(0).GetCompact() = 0, hash 0.
    const zero: [32]u8 = @splat(0);
    try std.testing.expect(!checkProofOfWork(zero, 0));
}

test "PoW: a target above powLimit is refused whatever the hash (finding #12 / A-1, nBits 0x2100ffff)" {
    const zero: [32]u8 = @splat(0);
    // Track A's case: a legal compact encoding (exponent 33, mantissa 0x00ffff) whose target
    // is 0xffff << 240, far above powLimit; the all-zero header hash used to pass.
    try std.testing.expect(!checkProofOfWork(zero, 0x2100ffff));
    const header = BlockHeader{
        .version = 0,
        .prev_block_hash = zero,
        .merkle_root = zero,
        .timestamp = 0,
        .bits = 0x2100ffff,
        .nonce = 0,
    };
    try std.testing.expect(!verifyProofOfWork(header));

    // The edge, both sides, as Core compares `target > powLimit` (a mantissa with bit 23
    // set, e.g. 0x1cffffff, is a negative encoding and already refused above):
    //   0x1d00ffff -> 0x00000000ffff0000..  <= powLimit  accepted (hash == target passes)
    //   0x1c7fffff -> 0x000000007fffff00..  <= powLimit  accepted
    //   0x1d010000 -> 0x0000000100000000..  >  powLimit  refused
    //   0x1e00ffff -> 0x000000ffff000000..  >  powLimit  refused
    try std.testing.expect(checkProofOfWork(decodeCompactTarget(0x1d00ffff), 0x1d00ffff));
    try std.testing.expect(checkProofOfWork(zero, 0x1c7fffff));
    try std.testing.expect(!checkProofOfWork(zero, 0x1d010000));
    try std.testing.expect(!checkProofOfWork(zero, 0x1e00ffff));
    // powLimit itself, little-endian, is exactly what the comment on POW_LIMIT says.
    try std.testing.expectEqualSlices(u8, &hashFromBigEndianHex("00000000ffffffffffffffffffffffffffffffffffffffffffffffffffffffff"), &POW_LIMIT);
}

test "calculateDifficulty is 0 for a target Bitcoin mainnet would refuse" {
    // Zero, negative, zero-mantissa and overflowing encodings decode to the zero target, whose
    // 248 leading zero bits would read as maximum difficulty; targets above powLimit are
    // refused by checkProofOfWork too.
    for ([_]u32{ 0, 0x1d80ffff, 0x1d000000, 0x22000100, 0xff7fffff, 0x2100ffff, 0x1e00ffff, 0x1d010000 }) |bits| {
        try std.testing.expectEqual(@as(u64, 0), calculateDifficulty(bits));
    }
    try std.testing.expectEqual(@as(u64, 1), calculateDifficulty(0x1d00ffff));

    // So a header chain checked without PoW gains no work from such headers.
    const header = BlockHeader{ .version = 1, .prev_block_hash = @splat(0), .merkle_root = @splat(0), .timestamp = 0, .bits = 0, .nonce = 0 };
    try std.testing.expectEqual(@as(u64, 0), try verifyHeaderChain(&[_]BlockHeader{header}, @splat(0), false));
}

/// Bitcoin's Merkle root: each level pairs nodes left to right, an odd level's last node with
/// itself (Bitcoin Core consensus/merkle.cpp ComputeMerkleRoot, without the mutation flag).
fn testMerkleRoot(leaves: []const Hash) Hash {
    var level: [64]Hash = undefined;
    @memcpy(level[0..leaves.len], leaves);
    var width = leaves.len;
    while (width > 1) {
        var i: usize = 0;
        while (i < width) : (i += 2) {
            level[i / 2] = hashPair(level[i], level[if (i + 1 < width) i + 1 else i]);
        }
        width = (width + 1) / 2;
    }
    return level[0];
}

/// The sibling path for `index` under the same rule.
fn testMerkleProof(leaves: []const Hash, index: usize, out: []Hash) []Hash {
    var level: [64]Hash = undefined;
    @memcpy(level[0..leaves.len], leaves);
    var width = leaves.len;
    var idx = index;
    var depth: usize = 0;
    while (width > 1) {
        const sibling = idx ^ 1;
        out[depth] = level[if (sibling < width) sibling else idx];
        depth += 1;
        var i: usize = 0;
        while (i < width) : (i += 2) {
            level[i / 2] = hashPair(level[i], level[if (i + 1 < width) i + 1 else i]);
        }
        width = (width + 1) / 2;
        idx >>= 1;
    }
    return out[0..depth];
}

test "verifyMerkleProof enforces odd-node self-pairing and refuses equal pairs (CVE-2012-2459)" {
    var leaves: [17]Hash = undefined;
    for (&leaves, 0..) |*leaf, i| leaf.* = hashDoubleSha256(&[_]u8{ 't', 'x', @intCast(i) });
    var path: [8]Hash = undefined;

    // Every genuine proof in blocks of 1 to 17 transactions still verifies.
    for (1..leaves.len + 1) |count| {
        const root = testMerkleRoot(leaves[0..count]);
        for (0..count) |index| {
            const proof = MerkleProof{ .hashes = testMerkleProof(leaves[0..count], index, &path), .index = @intCast(index), .tx_count = @intCast(count) };
            try std.testing.expect(verifyMerkleProof(leaves[index], root, proof));
        }
    }

    // In a claimed 3-transaction block the third leaf must pair with itself. A distinct
    // sibling x is the root of [t0, t1, t2, x], a different block.
    const t = leaves[0..3];
    const left = hashPair(t[0], t[1]);
    const x = hashDoubleSha256("not in the block");
    const root_with_x = hashPair(left, hashPair(t[2], x));
    try std.testing.expect(!verifyMerkleProof(t[2], root_with_x, .{ .hashes = &[_]Hash{ x, left }, .index = 2, .tx_count = 3 }));

    // The mutated 4-leaf tree [t0, t1, t2, t2] shares the 3-transaction root; claiming it as
    // a 4-transaction block pairs t2 with an equal sibling, which no real block contains.
    const root3 = testMerkleRoot(t);
    try std.testing.expect(verifyMerkleProof(t[2], root3, .{ .hashes = &[_]Hash{ t[2], left }, .index = 2, .tx_count = 3 }));
    try std.testing.expect(!verifyMerkleProof(t[2], root3, .{ .hashes = &[_]Hash{ t[2], left }, .index = 2, .tx_count = 4 }));
    try std.testing.expect(!verifyMerkleProof(t[2], root3, .{ .hashes = &[_]Hash{ t[2], left }, .index = 3, .tx_count = 4 }));

    // The same rules one level up: in a 5-transaction block, level 1 has three nodes and the
    // third must pair with itself.
    const five = leaves[0..5];
    const root5 = testMerkleRoot(five);
    const h4 = hashPair(five[4], five[4]);
    const h0123 = hashPair(hashPair(five[0], five[1]), hashPair(five[2], five[3]));
    try std.testing.expect(verifyMerkleProof(five[4], root5, .{ .hashes = &[_]Hash{ five[4], h4, h0123 }, .index = 4, .tx_count = 5 }));
    const y = hashDoubleSha256("y");
    const forged = hashPair(h0123, hashPair(h4, y));
    try std.testing.expect(!verifyMerkleProof(five[4], forged, .{ .hashes = &[_]Hash{ five[4], y, h0123 }, .index = 4, .tx_count = 5 }));
}

test "Hash Comparison" {
    const smaller = @as([31]u8, @splat(0x00)) ++ [_]u8{0x01};
    const larger = @as([31]u8, @splat(0x00)) ++ [_]u8{0x02};
    const equal = @as([31]u8, @splat(0x00)) ++ [_]u8{0x01};

    try std.testing.expectEqual(@as(i32, -1), compareHash(smaller, larger));
    try std.testing.expectEqual(@as(i32, 1), compareHash(larger, smaller));
    try std.testing.expectEqual(@as(i32, 0), compareHash(smaller, equal));
}
