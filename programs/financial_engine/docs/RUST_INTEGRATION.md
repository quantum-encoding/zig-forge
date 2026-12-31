# financial_engine from Rust

`zig build ffi` makes `zig-out/lib/libfinancial_engine.a`. Its functions are in
[financial_engine.h](../include/financial_engine.h). It needs ZeroMQ (`libzmq`).

```rust
// build.rs
fn main() {
    println!("cargo:rustc-link-search=native=/path/to/financial_engine/zig-out/lib");
    println!("cargo:rustc-link-lib=static=financial_engine");
    println!("cargo:rustc-link-lib=zmq");
}
```

The structures hold 128-bit integers. Rust lays them out as C does on x86_64 from version 1.77 on.

```rust
use std::os::raw::{c_char, c_int};

#[repr(C)]
pub struct Engine { _private: [u8; 0] }

#[repr(C)]
pub struct Config {
    pub max_order_rate: u32,
    pub max_message_rate: u32,
    pub latency_threshold_us: u32,
    pub tick_buffer_size: u32,
    pub enable_logging: bool,
    pub max_position_value: i128,
    pub max_spread_value: i128,
    pub min_edge_value: i128,
    pub tick_window: u32,
    pub executor_type: c_int, // 0 paper, 2 none
}

#[repr(C)]
pub struct MarketTick {
    pub symbol_ptr: *const u8,
    pub symbol_len: u32, // 1 to 32
    pub bid_value: i128,
    pub ask_value: i128,
    pub bid_size_value: i128,
    pub ask_size_value: i128,
    pub timestamp: i64,
    pub sequence: u64,
}

#[repr(C)]
pub struct Stats {
    pub ticks_processed: u64,
    pub signals_generated: u64,
    pub orders_sent: u64,
    pub trades_executed: u64,
    pub avg_latency_us: u64,
    pub peak_latency_us: u64,
    pub queue_depth: u32, // always 0
    pub queue_capacity: u32,
}

extern "C" {
    pub fn hft_engine_create(config: *const Config, error: *mut c_int) -> *mut Engine;
    pub fn hft_engine_destroy(engine: *mut Engine);
    pub fn hft_process_tick(engine: *mut Engine, tick: *const MarketTick) -> c_int;
    pub fn hft_get_stats(engine: *const Engine, stats: *mut Stats) -> c_int;
    pub fn hft_error_string(error: c_int) -> *const c_char;
}

/// Prices and quantities are whole numbers of 0.000000001.
pub const ONE: i128 = 1_000_000_000;
```

- 0 is success; the header lists the other results. `hft_engine_create` returns null when it fails.
- `max_order_rate`, `max_message_rate`, `tick_buffer_size` and `tick_window` may not be 0.
- `max_order_rate`, `max_message_rate`, `max_position_value` and `max_spread_value` are not enforced. The strategy
  goes by `min_edge_value` alone.
- Use an engine from one thread, and destroy it once.
- `hft_get_signal` returns what `hft_push_signal` put in. The strategy's own signals are not in that queue; the
  statistics count them.

`zig build core` makes `libfinancial_core.a`, the decimals and the strategy alone, without ZeroMQ:
[financial_core.h](../include/financial_core.h).
