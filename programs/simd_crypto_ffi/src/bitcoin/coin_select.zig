// =============================================================================
// Coin Selection Module
// =============================================================================
// Chooses which UTXOs pay for a transaction. What counts, in this order:
//
// 1. The fee the transaction pays, with what is too little for a change output.
// 2. No change output, if the caller prefers that.
// 3. Few inputs: each one links another address to the others.
//
// A UTXO that costs more to spend than it holds is never chosen. Anybody can send such dust to
// a known address, and joining it would cost its owner money and privacy.
// =============================================================================

const std = @import("std");
const tx_builder = @import("tx_builder.zig");

/// Coin selection error types
pub const CoinSelectError = error{
    InsufficientFunds,
    NoUtxosAvailable,
    TargetBelowDust,
    TooManyUtxos,
    SelectionFailed,
    /// The UTXO values sum past 2^64 - 1: no real UTXO set does, so the list is corrupt.
    AmountOutOfRange,
};

/// Result of coin selection
pub const SelectionResult = struct {
    /// Indices of selected UTXOs from the input array
    selected_indices: [MAX_SELECTION]usize,
    /// Number of selected UTXOs
    selected_count: usize,
    /// Total value of selected UTXOs
    total_value: u64,
    /// Expected change amount (0 if exact match)
    change_amount: u64,
    /// Whether this was an exact match (no change needed)
    is_exact_match: bool,
    /// Algorithm used for selection
    algorithm_used: Algorithm,

    pub const MAX_SELECTION: usize = 256;
};

/// Available selection algorithms
pub const Algorithm = enum(u8) {
    branch_and_bound = 0,
    largest_first = 1,
    smallest_first = 2,
    manual = 3,
};

/// Coin selection parameters
pub const SelectionParams = struct {
    /// Target amount to send (in satoshis)
    target_amount: u64,
    /// Fee rate in satoshis per virtual byte
    fee_rate: u64,
    /// Number of outputs (affects fee calculation)
    output_count: usize,
    /// Minimum change amount (below this, add to fee instead)
    min_change: u64,
    /// Between selections with the same fee, take one without change
    prefer_no_change: bool,
    /// Virtual bytes of the outputs beyond OUTPUT_VSIZE_P2WPKH each: 12 for a P2TR or P2WSH
    /// output, 3 for P2PKH, 1 for P2SH.
    extra_output_vsize: u32 = 0,

    /// Default parameters for typical P2WPKH transaction
    pub fn default(target: u64, fee_rate: u64) SelectionParams {
        return SelectionParams{
            .target_amount = target,
            .fee_rate = fee_rate,
            .output_count = 1,
            .min_change = tx_builder.DUST_LIMIT,
            .prefer_no_change = true,
        };
    }
};

/// UTXO for coin selection (minimal data needed for selection)
pub const CoinUtxo = struct {
    /// Value in satoshis
    value: u64,
    /// Original index in the UTXO pool
    original_index: usize,
    /// Size contribution for this input type (vbytes)
    /// P2WPKH input: ~68 vbytes (witness data has 75% discount)
    input_vsize: usize,

    /// Default P2WPKH input size
    pub fn p2wpkh(value: u64, index: usize) CoinUtxo {
        return CoinUtxo{
            .value = value,
            .original_index = index,
            .input_vsize = INPUT_VSIZE_P2WPKH,
        };
    }
};

// =============================================================================
// Constants
// =============================================================================

/// P2WPKH input virtual size (68 vbytes)
/// - 32 bytes txid
/// - 4 bytes vout
/// - 1 byte scriptSig length (0 for SegWit)
/// - 4 bytes sequence
/// - Witness: (1 + 72 + 1 + 33) / 4 = ~27 vbytes
pub const INPUT_VSIZE_P2WPKH: usize = 68;

/// P2WPKH output size (31 bytes, no discount)
pub const OUTPUT_VSIZE_P2WPKH: usize = 31;

/// Transaction overhead (version + locktime + segwit marker/flag + counts)
pub const TX_OVERHEAD_VSIZE: usize = 11;

/// Steps of the search for a selection without change
const SEARCH_STEPS: usize = 100_000;

// =============================================================================
// Main Selection Function
// =============================================================================
//
// Overflow discipline. UTXO values arrive from a block explorer and the target and fee rate
// from the caller, and the Apple slices compile overflow checks out, so no amount here is
// added or multiplied with a bare operator:
//   * the UTXO values are summed once with std.math.add; a list that sums past 2^64 - 1 is
//     corrupt and refused with AmountOutOfRange, which bounds every later partial sum;
//   * a fee or a target + fee that does not fit in 64 bits exceeds any total that does, so
//     it is InsufficientFunds, exactly.

/// Sum of every UTXO's value; AmountOutOfRange if it does not fit in a u64.
fn totalValue(utxos: []const CoinUtxo) CoinSelectError!u64 {
    var total: u64 = 0;
    for (utxos) |utxo| {
        total = std.math.add(u64, total, utxo.value) catch return CoinSelectError.AmountOutOfRange;
    }
    return total;
}

/// How a selection's value divides between the target, the fee and change.
const Settlement = struct {
    /// The change output's value; 0 when the transaction has no change output.
    change: u64,
    /// Value above the no-change fee that is not change and so also goes to the fee.
    surplus: u64,
};

/// Settle `total` from `input_count` inputs against the target, or null when it cannot pay
/// the target plus the fee of the transaction without a change output. A change output adds
/// OUTPUT_VSIZE_P2WPKH vbytes, so it is made only when the total still leaves at least
/// min_change, and DUST_LIMIT, after the fee for output_count + 1 outputs; otherwise the
/// whole excess over the no-change fee goes to the fee. Either way the fee paid covers the
/// transaction the result describes.
fn settle(total: u64, input_count: usize, params: SelectionParams) ?Settlement {
    const fee = feeFor(input_count, params.output_count, params) catch return null;
    const needed = std.math.add(u64, params.target_amount, fee) catch return null;
    if (total < needed) return null;
    const excess = total - needed;
    if (excess == 0) return .{ .change = 0, .surplus = 0 };

    const fee_with_change = feeFor(input_count, params.output_count +| 1, params) catch
        return .{ .change = 0, .surplus = excess };
    const needed_with_change = std.math.add(u64, params.target_amount, fee_with_change) catch
        return .{ .change = 0, .surplus = excess };
    // The builder refuses an output below DUST_LIMIT, and nodes do not relay one.
    const min_change = @max(params.min_change, tx_builder.DUST_LIMIT);
    if (total > needed_with_change and total - needed_with_change >= min_change) {
        return .{ .change = total - needed_with_change, .surplus = 0 };
    }
    return .{ .change = 0, .surplus = excess };
}

/// The fee for the target's outputs, or those and one of change.
fn feeFor(input_count: usize, output_count: usize, params: SelectionParams) error{Overflow}!u64 {
    const vsize = exactVsize(input_count, output_count) + params.extra_output_vsize;
    const fee = try std.math.mul(u128, vsize, params.fee_rate);
    return std.math.cast(u64, fee) orelse error.Overflow;
}

const Order = enum { largest_first, smallest_first };

/// The UTXOs worth spending, in order.
const Coins = struct {
    buffer: [SelectionResult.MAX_SELECTION]CoinUtxo,
    len: usize,

    fn init(utxos: []const CoinUtxo, params: SelectionParams, order: Order) CoinSelectError!Coins {
        if (utxos.len == 0) return CoinSelectError.NoUtxosAvailable;
        // A selection over only the first MAX_SELECTION UTXOs would ignore the rest silently.
        if (utxos.len > SelectionResult.MAX_SELECTION) return CoinSelectError.TooManyUtxos;
        _ = try totalValue(utxos);

        var self = Coins{ .buffer = undefined, .len = 0 };
        const cost = inputCost(params);
        for (utxos) |utxo| {
            if (utxo.value <= cost) continue;
            self.buffer[self.len] = utxo;
            self.len += 1;
        }
        std.sort.insertion(CoinUtxo, self.buffer[0..self.len], order, struct {
            fn before(o: Order, a: CoinUtxo, b: CoinUtxo) bool {
                return if (o == .largest_first) a.value > b.value else a.value < b.value;
            }
        }.before);
        return self;
    }

    fn slice(self: *const Coins) []const CoinUtxo {
        return self.buffer[0..self.len];
    }
};

/// What one more input adds to the fee.
fn inputCost(params: SelectionParams) u128 {
    return @as(u128, INPUT_VSIZE_P2WPKH) * params.fee_rate;
}

/// A selection that pays for its transaction.
const Candidate = struct {
    count: usize,
    total: u64,
    /// Everything that goes to the miner.
    fee: u64,
    change: u64,
    /// The total is the target and its fee, to the satoshi.
    exact: bool,

    fn init(total: u64, count: usize, params: SelectionParams) ?Candidate {
        const settled = settle(total, count, params) orelse return null;
        return .{
            .count = count,
            .total = total,
            .fee = total - params.target_amount - settled.change,
            .change = settled.change,
            .exact = settled.change == 0 and settled.surplus == 0,
        };
    }

    fn betterThan(self: Candidate, other: Candidate, params: SelectionParams) bool {
        if (self.fee != other.fee) return self.fee < other.fee;
        if (params.prefer_no_change and (self.change == 0) != (other.change == 0)) return self.change == 0;
        return self.count < other.count;
    }

    fn write(self: Candidate, coins: []const CoinUtxo, algorithm: Algorithm, result: *SelectionResult) void {
        for (coins, result.selected_indices[0..coins.len]) |coin, *index| index.* = coin.original_index;
        result.selected_count = self.count;
        result.total_value = self.total;
        result.change_amount = self.change;
        result.is_exact_match = self.exact;
        result.algorithm_used = algorithm;
    }
};

/// The best selection among the first coin, the first two, the first three...
fn bestPrefix(coins: []const CoinUtxo, params: SelectionParams) CoinSelectError!Candidate {
    var best: ?Candidate = null;
    var total: u64 = 0;
    for (coins, 1..) |coin, count| {
        total += coin.value;
        const candidate = Candidate.init(total, count, params) orelse continue;
        if (best == null or candidate.betterThan(best.?, params)) best = candidate;
    }
    return best orelse CoinSelectError.InsufficientFunds;
}

/// Select UTXOs to fund a transaction: the best selection largestFirst has, or one without
/// change that is better still and has no more inputs. The fee is never above largestFirst's.
///
/// Parameters:
/// - utxos: Available UTXOs to select from (at most SelectionResult.MAX_SELECTION)
/// - params: Selection parameters (target, fee rate, etc.)
/// - result: Output selection result
pub fn selectCoins(
    utxos: []const CoinUtxo,
    params: SelectionParams,
    result: *SelectionResult,
) CoinSelectError!void {
    if (utxos.len == 0) return CoinSelectError.NoUtxosAvailable;
    if (utxos.len > SelectionResult.MAX_SELECTION) return CoinSelectError.TooManyUtxos;
    if (params.target_amount < tx_builder.DUST_LIMIT) return CoinSelectError.TargetBelowDust;

    const coins = try Coins.init(utxos, params, .largest_first);
    const prefix = try bestPrefix(coins.slice(), params);
    if (searchWithoutChange(coins.slice(), params, prefix, result)) return;
    prefix.write(coins.slice()[0..prefix.count], .largest_first, result);
}

// =============================================================================
// Branch and Bound
// =============================================================================

/// Look for a selection better than `bound`, with at most as many inputs. `coins` are sorted
/// by descending value, all worth more than an input costs. Returns whether `result` has one.
///
/// Only selections without change can be better: one with change pays the same fee as the
/// largest coins in the same number do, and bestPrefix has seen those. Without change, the fee
/// is the total less the target, which bounds the total from above.
fn searchWithoutChange(
    coins: []const CoinUtxo,
    params: SelectionParams,
    bound: Candidate,
    result: *SelectionResult,
) bool {
    const cost: u64 = std.math.cast(u64, inputCost(params)) orelse return false;
    // What the coins must hold beyond the cost of their own inputs.
    const fixed_fee = feeFor(0, params.output_count, params) catch return false;
    const needed = std.math.add(u64, params.target_amount, fixed_fee) catch return false;

    // worth[i]: the first i coins, each less the cost of its input.
    var worth: [SelectionResult.MAX_SELECTION + 1]u64 = undefined;
    worth[0] = 0;
    for (coins, 0..) |coin, i| worth[i + 1] = worth[i] + (coin.value - cost);

    var best = bound;
    var found = false;
    var chosen: [SelectionResult.MAX_SELECTION]usize = undefined;
    var count: usize = 0;
    var total: u64 = 0;
    var total_worth: u64 = 0;
    var next: usize = 0;

    for (0..SEARCH_STEPS) |_| {
        const room = @min(bound.count - count, coins.len - next);
        const reachable = total_worth + (worth[next + room] - worth[next]);
        if (room > 0 and reachable >= needed) {
            chosen[count] = next;
            count += 1;
            total += coins[next].value;
            total_worth += coins[next].value - cost;
            next += 1;
            if (total - @min(total, params.target_amount) <= best.fee) {
                if (total_worth < needed) continue;
                if (Candidate.init(total, count, params)) |candidate| {
                    if (candidate.betterThan(best, params)) {
                        best = candidate;
                        found = true;
                        var picked: [SelectionResult.MAX_SELECTION]CoinUtxo = undefined;
                        for (chosen[0..count], picked[0..count]) |from, *to| to.* = coins[from];
                        candidate.write(picked[0..count], .branch_and_bound, result);
                    }
                }
            }
        }
        // More coins only raise the total: put the last one back and go on after it, past
        // coins of the same value, which lead to the same selections.
        if (count == 0) break;
        count -= 1;
        const last = coins[chosen[count]].value;
        total -= last;
        total_worth -= last - cost;
        next = chosen[count] + 1;
        while (next < coins.len and coins[next].value == last) next += 1;
    }
    return found;
}

// =============================================================================
// Largest-First, Smallest-First
// =============================================================================

fn selectInOrder(utxos: []const CoinUtxo, params: SelectionParams, result: *SelectionResult, order: Order) CoinSelectError!void {
    const coins = try Coins.init(utxos, params, order);
    const prefix = try bestPrefix(coins.slice(), params);
    prefix.write(coins.slice()[0..prefix.count], switch (order) {
        .largest_first => .largest_first,
        .smallest_first => .smallest_first,
    }, result);
}

/// Largest-First coin selection: the largest UTXOs, as many as make the fee lowest. Fails only
/// if no selection could pay.
pub fn largestFirst(utxos: []const CoinUtxo, params: SelectionParams, result: *SelectionResult) CoinSelectError!void {
    return selectInOrder(utxos, params, result, .largest_first);
}

/// Smallest-First coin selection: the smallest UTXOs worth spending. Good for consolidating,
/// but it has more inputs, so a larger fee, and links more addresses. Fails only if no
/// selection could pay.
pub fn smallestFirst(utxos: []const CoinUtxo, params: SelectionParams, result: *SelectionResult) CoinSelectError!void {
    return selectInOrder(utxos, params, result, .smallest_first);
}

// =============================================================================
// Utility Functions
// =============================================================================

/// Calculate transaction fee in satoshis: estimateVsize * fee_rate, exact whenever the fee fits
/// in a u64 (a rate of 0 is a fee of 0 however large the size); error.Overflow otherwise.
///
/// Parameters:
/// - input_count: Number of inputs
/// - output_count: Number of outputs
/// - fee_rate: Satoshis per virtual byte
pub fn calculateFee(input_count: usize, output_count: usize, fee_rate: u64) error{Overflow}!u64 {
    // The size is below 2^71, so the product overflows u128 only when it is far past 2^64.
    const fee = try std.math.mul(u128, exactVsize(input_count, output_count), fee_rate);
    return std.math.cast(u64, fee) orelse error.Overflow;
}

/// Estimate transaction virtual size; error.Overflow if it does not fit in a u64.
pub fn estimateVsize(input_count: usize, output_count: usize) error{Overflow}!u64 {
    return std.math.cast(u64, exactVsize(input_count, output_count)) orelse error.Overflow;
}

/// 11 + 68 * inputs + 31 * outputs, below 2^71 for any counts: the size with the longest
/// signatures. Up to 4 vbytes short from 253 inputs or outputs on, where a count takes three
/// bytes.
fn exactVsize(input_count: usize, output_count: usize) u128 {
    // P2WPKH transaction structure:
    // - 4 bytes version
    // - 1 byte marker (0x00)
    // - 1 byte flag (0x01)
    // - 1-3 bytes input count (varint)
    // - inputs: 68 vbytes each for P2WPKH
    // - 1-3 bytes output count (varint)
    // - outputs: 31 bytes each for P2WPKH
    // - 4 bytes locktime
    return @as(u128, TX_OVERHEAD_VSIZE) +
        @as(u128, input_count) * INPUT_VSIZE_P2WPKH +
        @as(u128, output_count) * OUTPUT_VSIZE_P2WPKH;
}

/// Check if a value is above dust threshold
pub fn isAboveDust(value: u64) bool {
    return value >= tx_builder.DUST_LIMIT;
}

/// Calculate effective value of a UTXO at given fee rate (value minus cost to spend it),
/// clamped to i64: a value above maxInt(i64) or a spend cost that sinks it below
/// minInt(i64) saturates instead of wrapping.
pub fn effectiveValue(utxo: CoinUtxo, fee_rate: u64) i64 {
    // (2^64 - 1)^2 fits in a u128, so the cost is exact.
    const spend_cost = @as(u128, utxo.input_vsize) * fee_rate;
    const value: u128 = utxo.value;
    if (value >= spend_cost) {
        return std.math.cast(i64, value - spend_cost) orelse std.math.maxInt(i64);
    }
    const deficit = spend_cost - value;
    if (deficit >= @as(u128, 1) << 63) return std.math.minInt(i64);
    return -@as(i64, @intCast(deficit));
}

// =============================================================================
// Tests
// =============================================================================

test "calculate fee" {
    // 1 input, 1 output at 10 sat/vbyte
    // vsize = 11 (overhead) + 68 (input) + 31 (output) = 110
    const fee = try calculateFee(1, 1, 10);
    try std.testing.expectEqual(@as(u64, 1100), fee);
}

/// A settled selection pays at least the fee of the transaction it describes: the target's
/// outputs plus one change output when change_amount is non-zero, and change is never below
/// min_change.
fn expectFeeCovered(params: SelectionParams, result: SelectionResult) !void {
    const paid = result.total_value - params.target_amount - result.change_amount;
    const outputs = params.output_count + @intFromBool(result.change_amount > 0);
    try std.testing.expect(paid >= try calculateFee(result.selected_count, outputs, params.fee_rate));
    if (result.change_amount > 0) try std.testing.expect(result.change_amount >= params.min_change);
}

const Selector = *const fn ([]const CoinUtxo, SelectionParams, *SelectionResult) CoinSelectError!void;
const all_selectors = [_]Selector{ selectCoins, largestFirst, smallestFirst };

test "a change output is created only when its own fee is paid and min_change still remains" {
    var result: SelectionResult = undefined;

    // One 100 000-sat UTXO, target 98 300 at 10 sat/vB: one output costs 1100 in fees, two
    // cost 1410. The 600 left after the one-output fee would be 290 once the change output
    // pays for itself, below min_change, so it goes to the fee and no change is made.
    var one = [_]CoinUtxo{CoinUtxo.p2wpkh(100_000, 0)};
    const params = SelectionParams.default(98_300, 10);
    for (all_selectors) |select| {
        try select(&one, params, &result);
        try std.testing.expectEqual(@as(u64, 0), result.change_amount);
        try expectFeeCovered(params, result);
    }

    // Spending both of 100 000 + 50 000: the two-output fee is 2090, so change is 49 610.
    var two = [_]CoinUtxo{ CoinUtxo.p2wpkh(100_000, 0), CoinUtxo.p2wpkh(50_000, 1) };
    for (all_selectors) |select| {
        try select(&two, params, &result);
        try expectFeeCovered(params, result);
        if (result.selected_count == 2) try std.testing.expectEqual(@as(u64, 150_000 - 98_300 - 2090), result.change_amount);
    }

    // Across targets and rates, every algorithm either refuses or pays for what it builds.
    var three = [_]CoinUtxo{ CoinUtxo.p2wpkh(100_000, 0), CoinUtxo.p2wpkh(50_000, 1), CoinUtxo.p2wpkh(3_000, 2) };
    for ([_]u64{ 1_000, 10_000, 49_000, 98_300, 99_000, 120_000, 149_000, 151_000 }) |target| {
        for ([_]u64{ 1, 10, 37, 100 }) |rate| {
            const p = SelectionParams.default(target, rate);
            for (all_selectors) |select| {
                if (select(&three, p, &result)) |_| {
                    try expectFeeCovered(p, result);
                } else |err| try std.testing.expectEqual(CoinSelectError.InsufficientFunds, err);
            }
        }
    }
}

test "largest first basic" {
    var utxos = [_]CoinUtxo{
        CoinUtxo.p2wpkh(50000, 0),
        CoinUtxo.p2wpkh(100000, 1),
        CoinUtxo.p2wpkh(25000, 2),
    };

    const params = SelectionParams.default(75000, 10);
    var result: SelectionResult = undefined;

    try largestFirst(&utxos, params, &result);

    // Should select the 100000 UTXO (largest)
    try std.testing.expectEqual(@as(usize, 1), result.selected_count);
    try std.testing.expectEqual(@as(usize, 1), result.selected_indices[0]); // Index of 100000
    try std.testing.expectEqual(@as(u64, 100000), result.total_value);
    try std.testing.expectEqual(Algorithm.largest_first, result.algorithm_used);
}

test "smallest first basic" {
    var utxos = [_]CoinUtxo{
        CoinUtxo.p2wpkh(50000, 0),
        CoinUtxo.p2wpkh(100000, 1),
        CoinUtxo.p2wpkh(25000, 2),
    };

    const params = SelectionParams.default(60000, 10);
    var result: SelectionResult = undefined;

    try smallestFirst(&utxos, params, &result);

    // Should select 25000 + 50000 first, then maybe 100000
    try std.testing.expect(result.selected_count >= 2);
    try std.testing.expectEqual(Algorithm.smallest_first, result.algorithm_used);
}

test "insufficient funds" {
    var utxos = [_]CoinUtxo{
        CoinUtxo.p2wpkh(10000, 0),
        CoinUtxo.p2wpkh(20000, 1),
    };

    const params = SelectionParams.default(100000, 10); // Target > available
    var result: SelectionResult = undefined;

    const err = selectCoins(&utxos, params, &result);
    try std.testing.expectError(CoinSelectError.InsufficientFunds, err);
}

test "a coin that matches exactly is taken over a larger one with change" {
    var utxos = [_]CoinUtxo{
        CoinUtxo.p2wpkh(50000, 7),
        CoinUtxo.p2wpkh(60000, 8),
        CoinUtxo.p2wpkh(40000, 9),
    };
    // One input and one output at 10 sat/vB cost 1100.
    var result: SelectionResult = undefined;
    try selectCoins(&utxos, SelectionParams.default(48900, 10), &result);
    try std.testing.expectEqual(@as(usize, 1), result.selected_count);
    try std.testing.expectEqual(@as(usize, 7), result.selected_indices[0]);
    try std.testing.expect(result.is_exact_match);
    try std.testing.expectEqual(@as(u64, 0), result.change_amount);
    try std.testing.expectEqual(Algorithm.branch_and_bound, result.algorithm_used);
}

test "no more coins are joined than the payment needs" {
    var result: SelectionResult = undefined;
    // Ten equal coins, any one of which is enough.
    var equal: [10]CoinUtxo = undefined;
    for (&equal, 0..) |*u, i| u.* = CoinUtxo.p2wpkh(100_000, i);
    for (all_selectors) |select| {
        try select(&equal, SelectionParams.default(50_000, 10), &result);
        try std.testing.expectEqual(@as(usize, 1), result.selected_count);
        try std.testing.expectEqual(@as(u64, 100_000 - 50_000 - 1410), result.change_amount);
    }
    // 546 sat are worth more than an input at 5 sat/vB costs, and less at 20.
    var dusted: [201]CoinUtxo = undefined;
    for (&dusted, 0..) |*u, i| u.* = CoinUtxo.p2wpkh(546, i);
    dusted[100] = CoinUtxo.p2wpkh(1_000_000, 100);
    try selectCoins(&dusted, SelectionParams.default(500_000, 5), &result);
    try std.testing.expectEqual(@as(usize, 1), result.selected_count);
    try std.testing.expectEqual(@as(usize, 100), result.selected_indices[0]);
    try std.testing.expectEqual(@as(u64, 1_000_000 - 500_000 - 705), result.change_amount);
    // Almost all of the wallet: dust that costs more than it holds must not make it fail.
    for (all_selectors) |select| {
        try select(&dusted, SelectionParams.default(997_000, 20), &result);
        try std.testing.expectEqual(@as(usize, 1), result.selected_count);
    }
}

test "larger outputs are paid for" {
    var utxos = [_]CoinUtxo{CoinUtxo.p2wpkh(100_000, 0)};
    var params = SelectionParams.default(50_000, 10);
    params.extra_output_vsize = 12;
    var result: SelectionResult = undefined;
    for (all_selectors) |select| {
        try select(&utxos, params, &result);
        try std.testing.expectEqual(@as(u64, 100_000 - 50_000 - 1410 - 120), result.change_amount);
    }
}

test "change below min_change or the dust limit goes to the fee" {
    var params = SelectionParams.default(50_000, 10);
    var result: SelectionResult = undefined;
    for ([_]u64{ 0, 0, 5000, 5000 }, [_]u64{ 545, 546, 4999, 5000 }, [_]u64{ 0, 546, 0, 5000 }) |min_change, left, change| {
        params.min_change = min_change;
        const utxos = [_]CoinUtxo{CoinUtxo.p2wpkh(50_000 + 1410 + left, 0)};
        for (all_selectors) |select| {
            try select(&utxos, params, &result);
            try std.testing.expectEqual(change, result.change_amount);
            try std.testing.expect(!result.is_exact_match);
        }
    }
}

/// Largest-first in its plain form: add the largest coin until the payment, its fee, and
/// min_change if there is change, are covered.
fn plainLargestFirst(utxos: []const CoinUtxo, params: SelectionParams) ?Candidate {
    var sorted: [16]CoinUtxo = undefined;
    @memcpy(sorted[0..utxos.len], utxos);
    std.sort.insertion(CoinUtxo, sorted[0..utxos.len], {}, struct {
        fn before(_: void, a: CoinUtxo, b: CoinUtxo) bool {
            return a.value > b.value;
        }
    }.before);
    var total: u64 = 0;
    for (sorted[0..utxos.len], 1..) |coin, count| {
        total += coin.value;
        if (Candidate.init(total, count, params)) |c| return c;
    }
    return null;
}

test "random wallets: never dearer than largest-first, and the best there is within its inputs" {
    // Bits for a repeatable test, not secrets.
    var prng = std.Random.DefaultPrng.init(20261226);
    const random = prng.random();
    var searched: usize = 0;
    for (0..4000) |_| {
        var buffer: [9]CoinUtxo = undefined;
        const utxos = buffer[0..random.intRangeAtMost(usize, 1, buffer.len)];
        const scale = random.intRangeAtMost(u6, 9, 20);
        var sum: u64 = 0;
        for (utxos, 0..) |*u, i| {
            u.* = CoinUtxo.p2wpkh(random.uintLessThan(u64, @as(u64, 1) << scale) + 1, i);
            sum += u.value;
        }
        var params = SelectionParams.default(546 + random.uintLessThan(u64, sum + 1), random.uintLessThan(u64, 40));
        params.output_count = random.intRangeAtMost(usize, 1, 3);
        params.prefer_no_change = random.boolean();
        params.extra_output_vsize = random.uintLessThan(u32, 13);
        params.min_change = random.uintLessThan(u64, 2000);
        // Half of the targets are what some of the coins leave after the fee, exactly.
        if (random.boolean()) {
            const some = random.intRangeAtMost(usize, 1, utxos.len);
            var part: u64 = 0;
            for (utxos[0..some]) |u| part += u.value;
            const fee = try feeFor(some, params.output_count, params);
            if (part >= fee + 546) params.target_amount = part - fee;
        }

        const plain = plainLargestFirst(utxos, params);
        var largest: SelectionResult = undefined;
        var result: SelectionResult = undefined;
        selectCoins(utxos, params, &result) catch |err| {
            // Every subset is tried below; none may pay.
            try std.testing.expectEqual(CoinSelectError.InsufficientFunds, err);
            for (1..@as(usize, 1) << @intCast(utxos.len)) |set| {
                try std.testing.expect(subset(utxos, set, params) == null);
            }
            continue;
        };
        try largestFirst(utxos, params, &largest);

        var seen: usize = 0;
        var total: u64 = 0;
        for (result.selected_indices[0..result.selected_count]) |i| {
            try std.testing.expect(seen & (@as(usize, 1) << @intCast(i)) == 0);
            seen |= @as(usize, 1) << @intCast(i);
            total += utxos[i].value;
        }
        try std.testing.expectEqual(total, result.total_value);
        const got = subset(utxos, seen, params).?;
        try std.testing.expectEqual(got.change, result.change_amount);
        if (plain) |p| try std.testing.expect(got.fee <= p.fee);
        try std.testing.expect(got.fee <= largest.total_value - params.target_amount - largest.change_amount);
        try std.testing.expect(got.count <= largest.selected_count);
        for (1..@as(usize, 1) << @intCast(utxos.len)) |set| {
            const other = subset(utxos, set, params) orelse continue;
            if (other.count > largest.selected_count) continue;
            // Written out, not betterThan: that is under test.
            try std.testing.expect(other.fee >= got.fee);
            if (other.fee > got.fee) continue;
            if (params.prefer_no_change and got.change == 0 and other.change != 0) continue;
            try std.testing.expect(!(params.prefer_no_change and got.change != 0 and other.change == 0));
            try std.testing.expect(other.count >= got.count);
        }
        searched += @intFromBool(result.algorithm_used == .branch_and_bound);
    }
    try std.testing.expect(searched > 500);
}

/// The selection of the coins whose bits are set, if it can pay.
fn subset(utxos: []const CoinUtxo, set: usize, params: SelectionParams) ?Candidate {
    var total: u64 = 0;
    for (utxos, 0..) |u, i| {
        if (set >> @intCast(i) & 1 != 0) total += u.value;
    }
    return Candidate.init(total, @popCount(set), params);
}

test "selection over more than MAX_SELECTION UTXOs is refused, not truncated" {
    var utxos: [SelectionResult.MAX_SELECTION + 1]CoinUtxo = undefined;
    for (&utxos, 0..) |*u, i| u.* = CoinUtxo.p2wpkh(1_000, i);
    // The one UTXO that could fund the target sits past the first MAX_SELECTION.
    utxos[SelectionResult.MAX_SELECTION] = CoinUtxo.p2wpkh(10_000_000, SelectionResult.MAX_SELECTION);
    const params = SelectionParams.default(5_000_000, 1);
    var result: SelectionResult = undefined;
    try std.testing.expectError(CoinSelectError.TooManyUtxos, largestFirst(&utxos, params, &result));
    try std.testing.expectError(CoinSelectError.TooManyUtxos, smallestFirst(&utxos, params, &result));
    try std.testing.expectError(CoinSelectError.TooManyUtxos, selectCoins(&utxos, params, &result));
}

test "amounts, fees and values that overflow 64 bits are refused or saturated, never wrapped" {
    const max = std.math.maxInt(u64);
    var result: SelectionResult = undefined;

    // A target of u64::MAX - 100 against one 10 000-sat UTXO: target + fee does not fit in
    // 64 bits, so no UTXO set can fund it.
    var one = [_]CoinUtxo{CoinUtxo.p2wpkh(10_000, 0)};
    const huge_target = SelectionParams.default(max - 100, 10);
    try std.testing.expectError(error.InsufficientFunds, selectCoins(&one, huge_target, &result));
    try std.testing.expectError(error.InsufficientFunds, largestFirst(&one, huge_target, &result));
    try std.testing.expectError(error.InsufficientFunds, smallestFirst(&one, huge_target, &result));

    // A fee rate whose fee does not fit in 64 bits can never be paid.
    var rich = [_]CoinUtxo{CoinUtxo.p2wpkh(max - 1, 0)};
    const huge_rate = SelectionParams.default(10_000, max / 50);
    try std.testing.expectError(error.InsufficientFunds, selectCoins(&rich, huge_rate, &result));
    try std.testing.expectError(error.InsufficientFunds, largestFirst(&rich, huge_rate, &result));
    try std.testing.expectError(error.InsufficientFunds, smallestFirst(&rich, huge_rate, &result));

    // UTXO values from an explorer that sum past 64 bits are a corrupt list, not 0 sats.
    var two = [_]CoinUtxo{ CoinUtxo.p2wpkh(1 << 63, 0), CoinUtxo.p2wpkh(1 << 63, 1) };
    const small = SelectionParams.default(1_000, 1);
    try std.testing.expectError(error.AmountOutOfRange, selectCoins(&two, small, &result));
    try std.testing.expectError(error.AmountOutOfRange, largestFirst(&two, small, &result));
    try std.testing.expectError(error.AmountOutOfRange, smallestFirst(&two, small, &result));

    // Effective value saturates at the ends of i64.
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), effectiveValue(CoinUtxo.p2wpkh(max, 0), 0));
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), effectiveValue(CoinUtxo.p2wpkh(0, 0), max));
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), effectiveValue(CoinUtxo.p2wpkh(0, 0), @as(u64, 1 << 63) / INPUT_VSIZE_P2WPKH + 1));
}

test "calculateFee and estimateVsize are exact whenever the result fits, Overflow otherwise" {
    // walletcore's prop_zig_fee_helpers_never_wrap grid, against a u128 oracle.
    const counts = [_]usize{ 0, 1, 2, 200, std.math.maxInt(u32), std.math.maxInt(usize) / 68, std.math.maxInt(usize) };
    const rates = [_]u64{ 0, 1, 1000, std.math.maxInt(u64) / 110, std.math.maxInt(u64) };
    for (counts) |i| for (counts) |o| {
        const vsize: u128 = 11 + 68 * @as(u128, i) + 31 * @as(u128, o);
        if (vsize <= std.math.maxInt(u64)) {
            try std.testing.expectEqual(@as(u64, @intCast(vsize)), try estimateVsize(i, o));
        } else {
            try std.testing.expectError(error.Overflow, estimateVsize(i, o));
        }
        for (rates) |r| {
            const fee = vsize *| r;
            if (fee <= std.math.maxInt(u64)) {
                try std.testing.expectEqual(@as(u64, @intCast(fee)), try calculateFee(i, o, r));
            } else {
                try std.testing.expectError(error.Overflow, calculateFee(i, o, r));
            }
        }
    };
}

test "calculateFee and estimateVsize report overflow" {
    try std.testing.expectError(error.Overflow, calculateFee(1, 1, std.math.maxInt(u64)));
    // The size of 2^32 - 1 inputs still fits.
    if (@sizeOf(usize) == 8) {
        try std.testing.expectError(error.Overflow, estimateVsize(std.math.maxInt(usize), 1));
        try std.testing.expectError(error.Overflow, estimateVsize(1, std.math.maxInt(usize)));
    }
    try std.testing.expectEqual(@as(u64, 110), try estimateVsize(1, 1));
}

test "effective value" {
    const utxo = CoinUtxo.p2wpkh(10000, 0);

    // At 10 sat/vb, cost to spend is 68 * 10 = 680
    // Effective value = 10000 - 680 = 9320
    const eff = effectiveValue(utxo, 10);
    try std.testing.expectEqual(@as(i64, 9320), eff);

    // At very high fee rate, effective value can be negative
    const eff_high = effectiveValue(utxo, 200);
    try std.testing.expect(eff_high < 0);
}

test "select coins integration" {
    var utxos = [_]CoinUtxo{
        CoinUtxo.p2wpkh(100000, 0),
        CoinUtxo.p2wpkh(50000, 1),
        CoinUtxo.p2wpkh(75000, 2),
    };

    const params = SelectionParams.default(80000, 5);
    var result: SelectionResult = undefined;

    try selectCoins(&utxos, params, &result);

    // Should find a valid selection
    try std.testing.expect(result.selected_count > 0);
    try std.testing.expect(result.total_value >= 80000);
}
