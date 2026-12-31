# zig_base58: functions and errors

### Functions

#### `encode(allocator, data: []const u8) ![]u8`
Encode binary data to Base58 string. Caller owns returned memory.

#### `decode(allocator, encoded: []const u8) ![]u8`
Decode Base58 string to binary data. Caller owns returned memory.

#### `encodeCheck(allocator, data: []const u8) ![]u8`
Encode with Base58Check (SHA-256d checksum). The caller is responsible for prepending the network version byte; prefer `encodeCheckVersioned` for wallet code.

#### `decodeCheck(allocator, encoded: []const u8) ![]u8`
Decode and verify Base58Check checksum (SHA-256d). Returns the payload with the checksum stripped, still including the version byte.

#### `encodeCheckVersioned(allocator, version: u8, payload: []const u8) ![]u8`
Encode `<version><payload><SHA256d(version||payload)[0..4]>`. Preferred for addresses — pass the network version byte (0x00 BTC P2PKH, 0x05 BTC P2SH, 0x1E DOGE, 0x30 LTC, 0x41 Tron) and the raw hash separately.

#### `decodeCheckVersioned(allocator, expected_version: u8, encoded: []const u8) ![]u8`
Decode, verify the SHA-256d checksum, AND verify the version byte. Returns just the payload bytes. Errors with `WrongVersion` on cross-network address reuse, `InvalidChecksum` on mutation, `PayloadTooShort` if length < 5.

#### `encodeWith(allocator, alphabet: *const Alphabet, data: []const u8) ![]u8`
#### `decodeWith(allocator, alphabet: *const Alphabet, encoded: []const u8) ![]u8`
Alphabet-parameterized variants. `encodeCheckWith` and `decodeCheckWith` are the same with the checksum: XRP Ledger addresses are `&Alphabet.ripple` with the version byte 0x00. Use `&Alphabet.ripple` for XRP, `&Alphabet.flickr` for Flickr short URLs, `&Alphabet.bitcoin` for the default.

### Types

#### `StreamEncoder`
Bounded convenience buffer. It accumulates writes into a fixed-capacity slab and
encodes the whole buffer at `finish()` — Base58 base conversion is non-streamable,
so this is a write-collector, not a true stream. `write` returns
`error.BufferTooSmall` past the capacity you pass to `init`.

```zig
var encoder = try StreamEncoder.init(allocator, 1024);
defer encoder.deinit();

try encoder.write(data_part_1);
try encoder.write(data_part_2);

const encoded = try encoder.finish();
defer allocator.free(encoded);
```

### Errors

- `InvalidCharacter` - Input contains character not in Base58 alphabet
- `InvalidChecksum` - Base58Check verification failed
- `InputTooLong` - Input exceeds its DoS cap (`MAX_DECODE_INPUT` for decoders, `MAX_ENCODE_INPUT` for encoders)
- `WrongVersion` - `decodeCheckVersioned` got a different version byte than expected (cross-network address reuse)
- `PayloadTooShort` - `decodeCheckVersioned` got fewer than 5 bytes (no room for version + checksum)

Empty input is not an error: encoding or decoding an empty slice returns an empty slice.

## Algorithm Overview

### Base58 Encoding

1. Convert binary data to base58 digits using repeated division
2. Prepend one '1' character for each leading zero byte in input
3. Map digits to Base58 alphabet characters

**Base58 Alphabet**: `123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz`

### Base58Check

1. Compute **double** SHA-256 over the data: `SHA256(SHA256(data))`
2. Append the first 4 bytes of that hash as a checksum
3. Encode (data || checksum) using standard Base58
4. To verify, decode, recompute SHA-256d over (decoded[..len-4]), and compare against decoded[len-4..]

Bitcoin, Tron, Dogecoin, and Litecoin all use this same SHA-256d construction. A single-SHA-256 variant is **not** compatible with any of them — every external wallet and exchange will reject such addresses.
