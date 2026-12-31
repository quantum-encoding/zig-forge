# zig_uuid

Makes and reads UUIDs (RFC 9562), as a Zig library and as the command `zuuid`: version 4 (random), 7 (sorted by
time), 1 (time), and 3 and 5 (from a name).

```sh
zig build
./zig-out/bin/zuuid              # version 4
./zig-out/bin/zuuid -n 10 v7
./zig-out/bin/zuuid parse 6ba7b810-9dad-11d1-80b4-00c04fd430c8
```

Versions 1 and 7 show when they were made, and versions 3 and 5 can be worked out from the name. A UUID is a name,
not a password.

## Library

The `uuid` module (`src/uuid.zig`) exposes the `UUID` struct and generator functions:

```zig
const uuid = @import("uuid");

const id = uuid.v4();          // random
const sortable = uuid.v7();    // timestamp-based, lexically sortable
const timed = uuid.v1();       // time-based (random node)
const named = uuid.v5(uuid.namespace_dns, "example.com"); // SHA-1 name-based

const parsed = try uuid.parse("6ba7b810-9dad-11d1-80b4-00c04fd430c8");
```

Additional helpers include `v1WithNode`, `v3`, `v7WithTimestamp`, batch generators (`v4Batch`, `v7Batch`), the `namespace_dns` / `namespace_url` / `namespace_oid` / `namespace_x500` constants, and per-UUID methods (`toString`, `toStringUpper`, `toUrn`, `getVersion`, `getVariant`, `getTimestamp`, `compare`, `eql`, `hash`, `isNil`).

## CLI

The `zuuid` tool (`src/main.zig`) generates and inspects UUIDs:

```
zuuid              Generate a v4 UUID
zuuid v1           Generate a v1 UUID (time-based)
zuuid v7           Generate a v7 UUID (timestamp, sortable)
zuuid -n 10 v7     Generate 10 v7 UUIDs
zuuid parse <uuid> Parse and inspect a UUID
```

## Tests

`zig build test` runs the tests, `zig build bench` measures the speed.
