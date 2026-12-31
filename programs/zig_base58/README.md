# zig_base58

Base58 and Base58Check, both ways, for Bitcoin, Tron, Dogecoin, Litecoin, Ripple and IPFS. It is a Zig module and the
command `zbase58`.

## Command

```sh
zig build
zig-out/bin/zbase58 encode "Hello World"                # JxF12TrwUP45BMd
zig-out/bin/zbase58 decode JxF12TrwUP45BMd
zig-out/bin/zbase58 check-encode "Payment data"         # with a checksum
zig-out/bin/zbase58 check-decode 82iP79GRURMpBqpbNs
```

## Library

```zig
const base58 = @import("base58");

const address = try base58.encodeCheckVersioned(allocator, 0x00, &hash); // 0x00: Bitcoin P2PKH
defer allocator.free(address);

const payload = try base58.decodeCheckVersioned(allocator, 0x00, address);
defer allocator.free(payload);
```

For addresses use the two `Versioned` functions: they refuse an address of another network (`WrongVersion`) and one with
a typing error (`InvalidChecksum`). [docs/API.md](docs/API.md) lists all functions, errors and alphabets.

## Limits

- The encoder takes at most 4,096 bytes, the decoder at most 1,024 characters. What the encoder makes of more than about
  750 bytes is too long for the decoder.
- `StreamEncoder` and `StreamDecoder` collect everything first and convert it at the end.
- Working buffers are zeroed before they are freed. The results are yours: zero them yourself if they hold a key.

## Tests

`zig build test` compares with Bitcoin Core's vectors and real addresses; `zig build bench` measures the speed. What was
checked: [AUDIT.md](AUDIT.md).
