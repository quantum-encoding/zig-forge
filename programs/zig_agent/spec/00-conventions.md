# 00 Conventions used by every spec file

The spec describes what `rust_agent` does at commit `3ff2cfd4` (see `README.md`) and says which part
of it the Zig v1 runtime builds. It is written for a builder who never opens the Rust source.

## Words

- **MUST / MUST NOT**: v1 behaviour the conformance goldens or a console depend on.
- **SHOULD**: v1 behaviour that is observed in the Rust and worth keeping, but no golden pins it.
- **Rust does X; v1 does Y**: the Rust behaviour is recorded for context and v1 deliberately differs.
- **Left out**: observed in the Rust, not built in v1. Each file ends with its own list.
- **Host**: whatever embeds the runtime (a CLI, AI Conductor through the FFI, a Zigix program). The
  Zig runtime never reads the environment, the filesystem layout or the clock on its own; it asks the
  host (see `12-host-interface.md`).

## Markers

- **[OS: macOS]**, **[OS: Linux]**, **[OS: POSIX]**: the behaviour depends on the operating system.
  Anything unmarked is pure computation and must behave identically on Zigix.
- **[accretion]**: the Rust does this, but it reads as layered fixes rather than design. Collected in
  `README.md`.
- **[open]**: a question for the operator before the builder starts. Collected in `README.md`.

## Wire notation

- JSON examples are exact unless a field value is written `<PLACEHOLDER>`; placeholders are listed in
  `../conformance/README.md` under "Masks".
- SSE frames are written as they appear on the wire, one `data:` line per frame, a blank line after.
- Numbers are tokens unless a unit is given. `k` means 1,000, not 1,024 (`156k` = 156,000).
- Field order in emitted JSON: the order shown in the examples. Consumers decode by key, but goldens
  compare byte-for-byte after masking, so v1 keeps the order.

## Section layout of each area file

1. Behaviour
2. Wire examples
3. Invariants
4. Numbers
5. Errors
6. Left out of v1
7. Sources (reviewer only): the Rust files and lines each section came from. The builder ignores it.
