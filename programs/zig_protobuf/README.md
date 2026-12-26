# zig_protobuf

Encodes and decodes Protocol Buffers, in the binary and the JSON form, and compiles .proto
files to Zig: a library and the command line tool `zprotoc`, in Zig without C or protoc. Its
second module, `grpc`, is a gRPC client and server for the services in those files.

proto2, proto3 and edition 2023. The library has no input or output of its own: it takes the
caller's allocator and buffers, and compiles for freestanding targets. `grpc` uses
`programs/zig_http2`; the module `protobuf` uses nothing.

## Use

```zig
// build.zig
const zig_protobuf = @import("zig_protobuf");
const dep = b.dependency("zig_protobuf", .{ .target = target, .optimize = optimize });
const protobuf = dep.module("protobuf");
exe.root_module.addImport("protobuf", protobuf);
exe.root_module.addImport("protos", zig_protobuf.generate(b, dep.namedLazyPath("zprotoc"), protobuf, .{
    .roots = &.{b.path("protos")}, // where imports are looked for
    .files = &.{"shop/order.proto"},
}));
```

```zig
const pb = @import("protobuf");
const Order = @import("protos").@"shop/order.proto".Order;

const order: Order = .{ .id = 7, .lines = &.{.{ .name = "tea", .count = 2 }} };
const bytes = try pb.encodeAlloc(gpa, order);

var arena: std.heap.ArenaAllocator = .init(gpa); // what is decoded lives here
defer arena.deinit();
const back = try pb.decode(Order, arena.allocator(), bytes, .{});

const text = try pb.json.encodeAlloc(gpa, order, .{});
const again = try pb.json.decode(Order, arena.allocator(), text, .{});
```

The build runs `zprotoc` for the machine that builds, and again when a .proto file or one it
imports is edited. By hand: `zprotoc -Iprotos --zig_out=src/gen --zig_index=protos.zig shop/order.proto`.

## Messages

Each message is a plain struct, and `.{}` is the empty message.

| .proto | Zig |
|---|---|
| field without presence | `x: T = 0` |
| field with presence, `required` | `x: ?T = null`; its default is `Order._defaults.x` |
| message | `?*const M` |
| `repeated` | `[]const T` |
| `map<K, V>` | `pb.Map(K, V)`: `get`, `entries` |
| `oneof` | `?Union = null` |
| enum | a non-exhaustive `enum(i32)`; aliases are declarations |
| extension | `X.get(arena, &msg, .{})`, `X.set(arena, &msg, value)` |
| service | the path, kind and types of each method, for `grpc` |

Fields this schema does not know are kept in `_unknown` and written again. Extensions are
there too, so a wrong value in one shows at `get`, unless `DecodeOptions.extensions` lists
the extension: then `decode` checks it.

JSON needs to be told what an `Any` may hold and which extensions there are:
`.{ .registry = .{ .messages = &.{pb.json.message(Order)}, .extensions = &.{pb.json.extension(X)} } }`.

## gRPC

```zig
const std = @import("std");
const grpc = @import("grpc"); // dep.module("grpc")
const Greeter = @import("protos").@"hello.proto".Greeter;
const hello = @import("protos").@"hello.proto";

const App = struct { greeting: []const u8 };

fn sayHello(app: *App, call: *grpc.server.Call(Greeter.SayHello), request: hello.Request) anyerror!hello.Reply {
    if (request.name.len == 0) return call.fail(.invalid_argument, "who?");
    return .{ .text = try std.fmt.allocPrint(call.arena(), "{s} {s}", .{ app.greeting, request.name }) };
}

/// Serves one connection.
fn serve(gpa: std.mem.Allocator, io: std.Io, net: std.Io.net.Stream, app: *App, clock: grpc.Clock) !void {
    const routes = [_]grpc.Route{grpc.unary(Greeter.SayHello, app, sayHello)};
    var socket: grpc.Socket = .{ .io = io, .net = net };
    var server: grpc.Server = try .init(gpa, &routes, .{}, clock);
    defer server.deinit();
    try server.serve(socket.stream(), null);
}

fn greet(gpa: std.mem.Allocator, io: std.Io, net: std.Io.net.Stream, arena: std.mem.Allocator, clock: grpc.Clock) !hello.Reply {
    var socket: grpc.Socket = .{ .io = io, .net = net };
    var client: grpc.Client = try .init(gpa, socket.stream(), .{ .authority = "localhost" }, clock);
    defer client.deinit();
    // error.CallFailed: client.status has the code and the message.
    return client.unary(Greeter.SayHello, arena, .{ .name = "world" }, .{ .timeout_ms = 1000 });
}
```

- Methods that stream: `grpc.streaming` on the server, where a value of your type has
  `message`, `end` and `ready` called; `client.start` on the client, with `send`, `endSend`,
  `receive`, `header`, `trailer`, `status`, `cancel` and `close`.
- The handlers of a connection run one at a time and must not block. A `Client` is for one
  thread; what waits for one of its calls moves them all.
- `grpc.Socket` is TCP over std.Io, on POSIX systems, `grpc.Secure` TLS over any stream, with a connection of
  `programs/zig_tls`. `examples/grpc` has a server and a client with both.
- Without I/O: give `Server.receive` the octets that came, send `Server.channel.pendingOutput`,
  and call `Server.run` at `Server.nextTime`. `Channel` is the same without handlers.

## Hostile input

- Messages, groups and JSON nest 100 deep at most (`max_depth`), also when encoding.
- A message takes 64 MiB of memory at most (`max_memory`); the arena it lives in takes blocks
  that grow by half, so it can hold more than was asked of it. Small input can ask for a lot: two
  octets make an empty submessage of some hundred octets. Set it to what a message of yours needs.
- Lengths are held against what is left of the input before memory is taken.
- Strings must be UTF-8 where the schema says so, when reading and when writing.
- Time grows with the size of the input: `protobuf-fuzz time` measures 22 shapes of input
  made to be slow.
- JSON: a member twice, two members of a oneof, a key twice in a map, and unknown members
  are refused (`ignore_unknown` allows the last).

- gRPC, each connection: a message of 4 MiB at most (`max_message`), 32 MiB received and not
  yet handled (`max_received`), 100 calls, 32 KiB of header, 1024 values of metadata. A
  request may take 16 MiB when decoded. What is handled gives its memory back; a buffer may be
  twice as large as what is in it, or 64 KiB.
- A call takes no more requests while 1 MiB of its answers waits (`max_queued`); one answer may
  be larger, so a server bounds what it answers.
- Sending and receiving take turns, so a client that takes a lot can still cancel, and `stop` is
  seen. One that takes nothing for a minute is given up (`write_timeout_ms`), and so is one that lets
  4 MiB of answers pile up (`max_unsent`).
- A connection is closed after 5 minutes without calls, or 4 without a sign of life. A call
  without a deadline can last for as long as the client answers. How many connections there may
  be is for the caller to bound.

`zprotoc` reads files up to 64 MiB. A message with tens of thousands of oneofs takes it seconds.

## Not supported

- The text format, except in option values. JSPB.
- Editions 2024 and later: `zprotoc` refuses such files.
- Messages whose type is known only at run time, and protoc's plugins.
- `source_code_info` in descriptor sets, and protoc's warnings.
- gRPC: compression, HTTP proxies, name resolution, load balancing, retries, reflection,
  health checks, and keepalive from the client.

## Tests

`zig build test` needs nothing from outside. It holds the library against the examples of the
encoding guide, 40 messages as Google's Python runtime writes them, and descriptors as protoc
writes them (`tests/golden`, made by `tools/record_goldens.py`); damages those messages with
the input and all memory against unreadable pages; lets each allocation fail; and compiles
the library for freestanding x86_64, aarch64 and riscv64. The gRPC client and server talk
with each other, and each with a peer that breaks the rules. `MUTATIONS.md` says what it notices.

Against programs that are not kept here, on x86_64 Linux on 25 December 2026:

| Tool | Against | Result |
|---|---|---|
| `zig build conformance`, `conformance_test_runner --enforce_recommended --maximum_edition 2023` | the conformance suite of protobuf 37.1 | 5,786 pass, none fails; 4 skipped, of its unstable edition. The suite of the text format is skipped |
| `tools/compare_protoc.py` | protoc 37.1, googleapis at 53f74ec4 | 7,558 of 7,558 files give the same descriptors, octet for octet |
| `zprotoc --zig_out` | googleapis | 7,481 files of Zig, all as `zig fmt` has them; the 3,835 outside `ads/googleads` type-check in one program |
| `tools/differential.py` | protoc 37.1, damaged .proto files | 15,600 in one run: both refuse 11,578, both give the same descriptors for 4,022 |
| `zig build fuzz` | itself: what it writes, it reads again | 2.9 million damaged messages, half of them in a build without safety checks |
| `tools/codec.py` | Google's Python runtime (upb), protobuf 7.37.1, on 26 December | 1.6 million random and damaged messages and 2.9 million JSON texts: both accept or both refuse, and read the same, but for what [AUDIT.md](AUDIT.md) lists |
| `tools/grpc_interop.sh` | the interoperability tests of grpc-go 1.86.0, its client with our server, our client with its server, over TCP and TLS 1.3 | all pass: 16 tests of its client, 14 of ours and one with 50 calls at once |
| `grpc-fuzz` | itself: limits and counts hold after each step | 61,000 conversations with a peer that says anything, half of them in a build without safety checks |

`tools/differential.py` leaves out one difference on purpose: protoc accepts `= -{ ... }` as
the value of an option and forgets the minus sign; `zprotoc` refuses it.

`grpc-attack`, of `zig build fuzz`, measures what a client can cost a server on purpose. Someone other
than the author has audited this program: [AUDIT.md](AUDIT.md).

`src/google` is generated from `protos` by `tools/regenerate.sh`, and a test compares the two.
`protos/README.md` has the sources and checksums of Google's files.
