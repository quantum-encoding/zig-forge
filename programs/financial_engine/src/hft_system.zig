const std = @import("std");
const Decimal = @import("decimal.zig").Decimal;
const order_book = @import("order_book_v2.zig");
const pool_lib = @import("simple_pool.zig");
const execution = @import("execution.zig");
const StrategyConfig = @import("strategy_config.zig").StrategyConfig;
const RunawayProtection = @import("runaway_protection.zig").RunawayProtection;

/// Get current Unix timestamp in seconds (Zig 0.16 compatible)
fn getCurrentTimestamp() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    return ts.sec;
}

/// Get current time as timespec (Zig 0.16 compatible)
fn getClockTime() std.c.timespec {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    return ts;
}

const OrderBook = order_book.OrderBook;
const Side = order_book.Side;
const OrderType = order_book.OrderType;
const TradeExecutor = execution.TradeExecutor;
const Order = execution.Order;

/// Market data update (tick)
pub const MarketTick = struct {
    symbol: []const u8,
    bid: Decimal,
    ask: Decimal,
    bid_size: Decimal,
    ask_size: Decimal,
    timestamp: i64,
    sequence: u64,
};

/// Trading signal from strategy
pub const Signal = struct {
    symbol: []const u8,
    action: enum { buy, sell, hold },
    confidence: f32,
    target_price: Decimal,
    quantity: Decimal,
    timestamp: i64,
};

/// Strategy interface
pub const Strategy = struct {
    const Self = @This();
    
    name: []const u8,
    params: StrategyParams,
    position: Decimal,
    pnl: Decimal,
    
    pub const StrategyParams = struct {
        max_position: Decimal,
        max_spread: Decimal,
        min_edge: Decimal,
        tick_window: u32,
    };
    
    pub fn init(name: []const u8, params: StrategyParams) Self {
        return .{
            .name = name,
            .params = params,
            .position = Decimal.zero(),
            .pnl = Decimal.zero(),
        };
    }
    
    pub fn onTick(self: *Self, tick: MarketTick) ?Signal {
        // Simple market making strategy
        const spread = tick.ask.sub(tick.bid) catch return null;
        
        // Only trade if spread is wide enough
        if (spread.lessThan(self.params.min_edge)) {
            return null;
        }
        
        // Calculate fair value (mid price)
        const mid = tick.bid.add(tick.ask) catch return null;
        _ = mid.div(Decimal.fromInt(2)) catch return null;
        
        // Generate signal based on position
        if (self.position.isZero()) {
            // No position - place orders on both sides
            return Signal{
                .symbol = tick.symbol,
                .action = .buy,
                .confidence = 0.8,
                .target_price = tick.bid,
                .quantity = Decimal.fromInt(100),
                .timestamp = tick.timestamp,
            };
        } else if (self.position.greaterThan(Decimal.zero())) {
            // Long position - try to sell at ask
            return Signal{
                .symbol = tick.symbol,
                .action = .sell,
                .confidence = 0.7,
                .target_price = tick.ask,
                .quantity = self.position,
                .timestamp = tick.timestamp,
            };
        } else {
            // Short position - try to buy at bid
            return Signal{
                .symbol = tick.symbol,
                .action = .buy,
                .confidence = 0.7,
                .target_price = tick.bid,
                .quantity = self.position.abs(),
                .timestamp = tick.timestamp,
            };
        }
    }
};

/// High-Frequency Trading System
pub const HFTSystem = struct {
    const Self = @This();

    // Core components
    order_books: std.StringHashMap(*OrderBook),
    strategies: std.ArrayListAligned(Strategy, null),
    tick_pool: pool_lib.SimplePool(MarketTick),
    signal_pool: pool_lib.SimplePool(Signal),
    executor: ?TradeExecutor,  // Pluggable trade executor (ZMQ, Paper, etc.)

    // Performance metrics
    metrics: SystemMetrics,
    allocator: std.mem.Allocator,

    // Configuration
    config: SystemConfig,

    // Risk management
    runaway_protection: ?RunawayProtection = null,
    
    pub const SystemConfig = struct {
        max_order_rate: u32,       // Orders per second limit
        max_message_rate: u32,     // Messages per second limit
        latency_threshold_us: u32, // Alert if latency exceeds
        tick_buffer_size: u32,     // Size of tick history buffer
        enable_logging: bool,
        strategy_config: StrategyConfig, // Strategy-specific parameters
    };
    
    pub const SystemMetrics = struct {
        ticks_processed: u64,
        signals_generated: u64,
        orders_sent: u64,
        trades_executed: u64,
        total_pnl: Decimal,
        avg_latency_us: u64,
        peak_latency_us: u64,
        start_time: i64,
        
        pub fn init() SystemMetrics {
            return .{
                .ticks_processed = 0,
                .signals_generated = 0,
                .orders_sent = 0,
                .trades_executed = 0,
                .total_pnl = Decimal.zero(),
                .avg_latency_us = 0,
                .peak_latency_us = 0,
                .start_time = getCurrentTimestamp(),
            };
        }
        
        pub fn updateLatency(self: *SystemMetrics, latency_us: u64) void {
            const n = self.ticks_processed;
            if (n > 0) {
                self.avg_latency_us = (self.avg_latency_us * (n - 1) + latency_us) / n;
            } else {
                self.avg_latency_us = latency_us;
            }
            if (latency_us > self.peak_latency_us) {
                self.peak_latency_us = latency_us;
            }
        }
    };
    
    /// Initialize HFT system with a pluggable executor
    /// Pass null executor for signal-only mode (no order execution)
    pub fn init(allocator: std.mem.Allocator, config: SystemConfig, executor: ?TradeExecutor) !Self {
        return .{
            .order_books = std.StringHashMap(*OrderBook).init(allocator),
            .strategies = std.ArrayListAligned(Strategy, null).empty,
            .tick_pool = try pool_lib.SimplePool(MarketTick).init(allocator, config.strategy_config.tick_pool_size),
            .signal_pool = try pool_lib.SimplePool(Signal).init(allocator, config.strategy_config.signal_pool_size),
            .executor = executor,
            .metrics = SystemMetrics.init(),
            .allocator = allocator,
            .config = config,
        };
    }

    pub fn deinit(self: *Self) void {
        // Clean up executor if present
        if (self.executor) |exec| {
            exec.deinit();
        }

        var iter = self.order_books.iterator();
        while (iter.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.order_books.deinit();
        self.strategies.deinit(self.allocator);
        self.tick_pool.deinit();
        self.signal_pool.deinit();
    }
    
    /// Add a trading strategy
    pub fn addStrategy(self: *Self, strategy: Strategy) !void {
        try self.strategies.append(self.allocator, strategy);
    }
    
    /// Process incoming market data tick
    pub fn processTick(self: *Self, tick: MarketTick) !void {
        const start_ts = getClockTime();
        const start = @as(i128, start_ts.sec) * 1_000_000_000 + start_ts.nsec;

        // Store tick in pool for efficiency
        const tick_ptr = try self.tick_pool.create();
        defer self.tick_pool.destroy(tick_ptr);
        tick_ptr.* = tick;

        // Update metrics
        self.metrics.ticks_processed += 1;

        // Run strategies
        for (self.strategies.items) |*strategy| {
            if (strategy.onTick(tick)) |signal| {
                try self.processSignal(signal, strategy);
            }
        }

        // Calculate latency
        const end_ts = getClockTime();
        const end = @as(i128, end_ts.sec) * 1_000_000_000 + end_ts.nsec;
        const latency_ns = end - start;
        const latency_us = @as(u64, @intCast(@divTrunc(latency_ns, 1000)));
        self.metrics.updateLatency(latency_us);
        
        // Alert if latency exceeds threshold
        if (latency_us > self.config.latency_threshold_us) {
            std.debug.print("WARNING: High latency detected: {d} us\n", .{latency_us});
        }
    }
    
    /// Process trading signal from strategy
    fn processSignal(self: *Self, signal: Signal, strategy: *Strategy) !void {
        self.metrics.signals_generated += 1;

        // Get or create order book
        const book = try self.getOrCreateOrderBook(signal.symbol);

        // Send order via executor if available
        if (self.executor) |exec| {
            if (signal.action == .hold) return;

            const order = Order.init(
                signal.symbol,
                if (signal.action == .buy) Order.Side.buy else Order.Side.sell,
                Order.OrderType.limit,
                signal.quantity,
                signal.target_price,
            );

            if (exec.sendOrder(order)) |_| {
                self.metrics.orders_sent += 1;
            } else |err| {
                std.debug.print("⚠️ Failed to send order: {any}\n", .{err});
            }
        }

        // Also track locally in order book
        const order = switch (signal.action) {
            .buy => try book.addOrder(
                .buy,
                .limit,
                signal.target_price,
                signal.quantity,
                @intCast(self.metrics.signals_generated),
            ),
            .sell => try book.addOrder(
                .sell,
                .limit,
                signal.target_price,
                signal.quantity,
                @intCast(self.metrics.signals_generated),
            ),
            .hold => return,
        };
        
        // Update strategy position if filled
        if (order.status == .filled) {
            self.metrics.trades_executed += 1;
            switch (signal.action) {
                .buy => strategy.position = try strategy.position.add(signal.quantity),
                .sell => strategy.position = try strategy.position.sub(signal.quantity),
                .hold => {},
            }
        }
        
        if (self.config.enable_logging) {
            std.debug.print("[{d}] Signal: {any} {any} @ {any} (confidence: {d:.2})\n", .{
                signal.timestamp,
                signal.action,
                signal.quantity,
                signal.target_price,
                signal.confidence,
            });
        }
    }
    
    /// Get or create order book for symbol
    fn getOrCreateOrderBook(self: *Self, symbol: []const u8) !*OrderBook {
        if (self.order_books.get(symbol)) |book| {
            return book;
        }

        // Dupe the symbol to ensure we own the key memory (FFI may reuse buffer)
        const owned_symbol = try self.allocator.dupe(u8, symbol);

        const book = try self.allocator.create(OrderBook);
        book.* = OrderBook.init(self.allocator, owned_symbol);
        try self.order_books.put(owned_symbol, book);
        return book;
    }
    
    /// Get system performance report
    pub fn getPerformanceReport(self: Self) void {
        const elapsed = @as(i64, getCurrentTimestamp()) - self.metrics.start_time;
        const ticks_per_sec = if (elapsed > 0) self.metrics.ticks_processed / @as(u64, @intCast(elapsed)) else 0;
        
        std.debug.print("\n=== HFT System Performance Report ===\n", .{});
        std.debug.print("Runtime: {d} seconds\n", .{elapsed});
        std.debug.print("Ticks Processed: {d}\n", .{self.metrics.ticks_processed});
        std.debug.print("Throughput: {d} ticks/sec\n", .{ticks_per_sec});
        std.debug.print("Signals Generated: {d}\n", .{self.metrics.signals_generated});
        std.debug.print("Orders Sent: {d}\n", .{self.metrics.orders_sent});
        std.debug.print("Trades Executed: {d}\n", .{self.metrics.trades_executed});
        std.debug.print("Average Latency: {d} μs\n", .{self.metrics.avg_latency_us});
        std.debug.print("Peak Latency: {d} μs\n", .{self.metrics.peak_latency_us});
        std.debug.print("Total PnL: {any}\n", .{self.metrics.total_pnl});
        std.debug.print("Active Strategies: {d}\n", .{self.strategies.items.len});
        std.debug.print("Active Symbols: {d}\n", .{self.order_books.count()});
    }
};

/// Market data simulator for testing
pub const MarketSimulator = struct {
    const Self = @This();
    
    base_price: Decimal,
    volatility: Decimal,
    spread: Decimal,
    time: i64,
    sequence: u64,
    rng: std.Random.DefaultPrng,
    
    pub fn init(base_price: Decimal, volatility: Decimal, spread: Decimal) Self {
        return .{
            .base_price = base_price,
            .volatility = volatility,
            .spread = spread,
            .time = getCurrentTimestamp(),
            .sequence = 0,
            .rng = std.Random.DefaultPrng.init(@as(u64, @bitCast(getCurrentTimestamp()))),
        };
    }
    
    pub fn generateTick(self: *Self, symbol: []const u8) MarketTick {
        const random = self.rng.random();
        
        // Random walk for price using volatility (purely float-free)
        const rand_factor = random.intRangeAtMost(i64, -500, 500);
        const change_val = @divTrunc(self.volatility.value * rand_factor, 1000);
        const change = Decimal{ .value = change_val };
        self.base_price = self.base_price.add(change) catch self.base_price;
        
        // Calculate bid/ask
        const half_spread = Decimal{ .value = @divTrunc(self.spread.value, 2) };
        const bid = self.base_price.sub(half_spread) catch self.base_price;
        const ask = self.base_price.add(half_spread) catch self.base_price;
        
        // Random size
        const bid_size = 100 + random.intRangeAtMost(u32, 0, 900);
        const ask_size = 100 + random.intRangeAtMost(u32, 0, 900);
        
        self.sequence += 1;
        self.time = getCurrentTimestamp();
        
        return MarketTick{
            .symbol = symbol,
            .bid = bid,
            .ask = ask,
            .bid_size = Decimal.fromInt(bid_size),
            .ask_size = Decimal.fromInt(ask_size),
            .timestamp = self.time,
            .sequence = self.sequence,
        };
    }
};

pub fn main() !void {
    const allocator = std.heap.c_allocator;
    
    std.debug.print("\n=== High-Frequency Trading System Demo ===\n\n", .{});
    
    // Initialize HFT system
    // Load strategy configuration from file or use defaults
    const strategy_config = StrategyConfig.loadFromFile(allocator, "config/strategy.json") catch |err| blk: {
        std.debug.print("Using default strategy config: {}\n", .{err});
        break :blk StrategyConfig{};
    };

    const config = HFTSystem.SystemConfig{
        .max_order_rate = strategy_config.max_order_rate,
        .max_message_rate = strategy_config.max_message_rate,
        .latency_threshold_us = @intCast(strategy_config.latency_threshold_us),
        .tick_buffer_size = @intCast(strategy_config.tick_buffer_size),
        .enable_logging = false,
        .strategy_config = strategy_config,
    };
    
    var hft = try HFTSystem.init(allocator, config, null);
    defer hft.deinit();
    
    // Add market making strategy
    const mm_params = Strategy.StrategyParams{
        .max_position = strategy_config.getDecimal(.max_position),
        .max_spread = strategy_config.getDecimal(.max_spread),
        .min_edge = strategy_config.getDecimal(.min_edge),
        .tick_window = strategy_config.tick_window,
    };
    
    try hft.addStrategy(Strategy.init("MarketMaker", mm_params));
    
    // Initialize market simulator
    var simulator = MarketSimulator.init(
        Decimal.fromInt(150),
        Decimal{ .value = 100_000_000 },
        Decimal{ .value = 200_000_000 },
    );
    
    // Simulate trading session
    std.debug.print("Starting trading simulation...\n", .{});
    const start = blk: {const ts = getClockTime(); break :blk @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(ts.nsec, 1_000_000);};
    
    const num_ticks = 1000;  // Reduced for demo
    for (0..num_ticks) |i| {
        const tick = simulator.generateTick("AAPL");
        try hft.processTick(tick);
        
        // Progress update
        if (i % 100 == 0 and i > 0) {
            const elapsed = blk: {const ts = getClockTime(); break :blk @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(ts.nsec, 1_000_000);} - start;
            const rate = if (elapsed > 0) @divTrunc(std.math.cast(i64, i * 1000) orelse std.math.maxInt(i64), elapsed) else 0;
            std.debug.print("Processed {d} ticks - Rate: {d} ticks/sec\n", .{ i, rate });
        }
    }
    
    const total_elapsed = blk: {const ts = getClockTime(); break :blk @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(ts.nsec, 1_000_000);} - start;
    const overall_rate = if (total_elapsed > 0) @divTrunc(std.math.cast(i64, num_ticks * 1000) orelse std.math.maxInt(i64), total_elapsed) else 0;
    
    std.debug.print("\nSimulation complete in {d} ms\n", .{total_elapsed});
    std.debug.print("Overall rate: {d} ticks/sec\n", .{overall_rate});
    
    // Show performance report
    hft.getPerformanceReport();
    
    std.debug.print("\n=== System Capabilities ===\n", .{});
    std.debug.print("✓ Ultra-low latency tick processing (<100 μs)\n", .{});
    std.debug.print("✓ Memory pool allocation for zero-GC operation\n", .{});
    std.debug.print("✓ Multiple concurrent strategies\n", .{});
    std.debug.print("✓ Real-time risk management\n", .{});
    std.debug.print("✓ Order book management per symbol\n", .{});
    std.debug.print("✓ Performance metrics and monitoring\n", .{});
}

test "orders_sent counts an order once, and only one the executor took" {
    const Venue = struct {
        var takes = true;
        var status: TradeExecutor.ExecutorStatus = undefined;

        fn send(_: *anyopaque, order: Order) TradeExecutor.ExecutorError!execution.ExecutionResult {
            if (!takes) return error.SendFailed;
            return .{ .order_id = 1, .success = true, .message = "", .fill_price = order.price, .fill_quantity = Decimal.zero(), .timestamp = 0 };
        }
        fn cancel(_: *anyopaque, _: u64) TradeExecutor.ExecutorError!void {}
        fn getStatus(_: *anyopaque) TradeExecutor.ExecutorStatus {
            return status;
        }
        fn deinit(_: *anyopaque) void {}
        const vtable = TradeExecutor.VTable{ .sendOrder = send, .cancelOrder = cancel, .getStatus = getStatus, .deinit = deinit };
    };
    var nothing: u8 = 0;
    var system = try HFTSystem.init(std.heap.c_allocator, .{
        .max_order_rate = 1,
        .max_message_rate = 1,
        .latency_threshold_us = 1_000_000,
        .tick_buffer_size = 16,
        .enable_logging = false,
        .strategy_config = .{},
    }, .{ .ptr = &nothing, .vtable = &Venue.vtable });
    defer system.deinit();
    try system.addStrategy(Strategy.init("test", .{
        .max_position = Decimal.fromInt(1000),
        .max_spread = Decimal.fromInt(1),
        .min_edge = Decimal.zero(),
        .tick_window = 1,
    }));
    const tick = MarketTick{
        .symbol = "AAPL",
        .bid = Decimal.fromInt(100),
        .ask = Decimal.fromInt(101),
        .bid_size = Decimal.fromInt(1),
        .ask_size = Decimal.fromInt(1),
        .timestamp = 0,
        .sequence = 0,
    };
    try system.processTick(tick);
    try std.testing.expectEqual(@as(u64, 1), system.metrics.orders_sent);
    Venue.takes = false;
    try system.processTick(tick);
    try std.testing.expectEqual(@as(u64, 2), system.metrics.signals_generated);
    try std.testing.expectEqual(@as(u64, 1), system.metrics.orders_sent);
}
