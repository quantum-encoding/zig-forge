# financial_engine

Parts of a trading system in Zig: decimal numbers, order books, risk limits, and clients for Alpaca and Coinbase.
Experimental and unaudited: try it with a paper trading account, not with real money.

```sh
zig build core           # static library: decimals and strategy signals, no dependencies
zig build ffi            # static library of the whole engine, needs ZeroMQ
zig build coinbase-fix   # static library: Coinbase FIX client, needs mbedTLS 3
```

The C headers are in [include/](include); [docs/RUST_INTEGRATION.md](docs/RUST_INTEGRATION.md) shows the use from Rust.

## Programs

A plain `zig build` makes these too, and needs ZeroMQ, libwebsockets and mbedTLS 3. `zig build test` runs the tests.

| Program | |
|---|---|
| `zig-financial-engine` | Simulated session: orders, trades and risk figures. No network |
| `hft-system` | Demonstration of a strategy on a simulated market |
| `live-trading` | Demonstration with placeholder keys and simulated data |
| `trading-api-test` | Places an order for 10 AAPL on your Alpaca **paper** account and cancels it |
| `real-hft-system` | Runs a strategy on Alpaca's data and prints its signals; it has no way to send orders |
| `signal-broadcast` | Sends or receives signals over ZeroMQ: `server` or `client` |

`trading-api-test` and `real-hft-system` read `ALPACA_API_KEY` and `ALPACA_API_SECRET` from the environment.

`real-hft-system` also needs `--config FILE`; `config/us_tech_regular.json` is an example. It wants at least one symbol.
`ALPACA_PAPER_TRADING`, if set, goes before the file's `paper_trading`: `true` is the paper account, anything else the
live one. Besides these, only `min_edge`, `latency_threshold_us` (a warning), `enable_logging` and
`run_duration_seconds` change what it does. The file's other settings are read, and none of the limits among them is
applied.

## What does not work

`scripts/synapse-ctl` and `src/c_api.zig` belong to a service with a part in Go (`go-bridge/`) that is not in this
repository; `start` fails for that reason. `deployment/` describes the same service, and its
Dockerfile does not build.

The strategy of the engine applies no limit on position, spread or order rate, whatever the settings say.
`src/runaway_protection.zig` has such limits and tests, but nothing asks it.

The full library sends no orders: its ZeroMQ executor is not connected, and asking for it gives paper trading.

## License

Proprietary
