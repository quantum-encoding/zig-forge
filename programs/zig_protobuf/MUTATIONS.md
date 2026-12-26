# zig_protobuf mutation record

`tools/mutate.py [ZIG] [WORKERS] [WORD...]` breaks one check at a time in copies of this
program and runs its tests, which must fail. It starts only when they pass unchanged. A change
that does not compile does not count.

Run on 26 December 2026 with the forge's Zig 0.17.0-p2, Debug, x86_64 Linux: **64 of 64 were
noticed.** The first run missed five: the encoder's depth, the ranges of Duration and of
Timestamp (read and written), reserved names, and options kept out of descriptors. Each has a
test since. Of those for gRPC four were missed at first: the test of a client that does not read
never got a whole message across, GOAWAY looked like a lost connection, a later `receive` gave
back the memory that a handler should have, and a server was told to stop just when its last
call was over.

| Check | File | Result | Failing tests |
|---|---|---|---|
| a length is held against what is left | `src/wire.zig` | caught | damaged goldens, with the input and all memory against unreadable pages |
| a varint ends within ten octets | `src/wire.zig` | caught | the run ends (crash or no end) |
| field number 0 is refused | `src/wire.zig` | caught | lengths, tags and groups that are wrong |
| a tag fits 32 bits | `src/wire.zig` | caught | lengths, tags and groups that are wrong; damaged goldens, with the input and all memory against unreadable pages |
| unknown groups count towards the depth | `src/wire.zig` | caught | nesting: 100 deep is the most, in messages, groups, unknown groups and maps |
| a group ends with its own number | `src/wire.zig` | caught | lengths, tags and groups that are wrong |
| messages nest max_depth deep at most | `src/binary.zig` | caught | nesting: 100 deep is the most, in messages, groups, unknown groups and maps |
| strings read are UTF-8 | `src/binary.zig` | caught | lengths, tags and groups that are wrong; memory: max_memory holds for all that the arena is asked for |
| the encoder's depth | `src/binary.zig` | caught | nesting: 100 deep is the most, in messages, groups, unknown groups and maps |
| the memory budget | `src/builder.zig` | caught | memory: small input cannot take more than max_memory; memory: max_memory holds for all that the arena is asked for |
| a slice grows only into its own room | `src/builder.zig` | caught | goldens: binary to binary, octet for octet; goldens: JSON to binary, octet for octet; goldens: binary to JSON; extensions: get, set, remove; defaults, closed enums, last value wins, merging; required fields; nesting: 100 deep is the most, in messages, groups, unknown groups and maps; memory: small input cannot take more than max_memory; time: a map that arrives in many small parts; damaged goldens, with the input and all memory against unreadable pages; each allocation failing in turn; JSON that is not JSON, and values that do not fit |
| required fields | `src/builder.zig` | caught | required fields; damaged goldens, with the input and all memory against unreadable pages |
| a key twice in a JSON object | `src/builder.zig` | caught | JSON that is not JSON, and values that do not fit |
| the last entry of a key counts | `src/builder.zig` | caught | defaults, closed enums, last value wins, merging |
| JSON nests max_depth deep at most | `src/json.zig` | caught | nesting: 100 deep is the most, in messages, groups, unknown groups and maps |
| a JSON member twice | `src/json.zig` | caught | JSON that is not JSON, and values that do not fit |
| two members of a oneof in JSON | `src/json.zig` | caught | JSON that is not JSON, and values that do not fit |
| JSON strings are UTF-8 | `src/json.zig` | caught | JSON that is not JSON, and values that do not fit |
| control characters in JSON strings | `src/json.zig` | caught | JSON that is not JSON, and values that do not fit |
| unknown JSON members are refused | `src/json.zig` | caught | JSON that is not JSON, and values that do not fit |
| skipping JSON takes no memory | `src/json.zig` | caught | memory: max_memory holds for all that the arena is asked for |
| the range of Duration | `src/time.zig` | caught | the ranges of Timestamp and Duration, as their .proto files give them |
| the range of Timestamp, read | `src/time.zig` | caught | the ranges of Timestamp and Duration, as their .proto files give them |
| the range of Timestamp, written | `src/time.zig` | caught | the ranges of Timestamp and Duration, as their .proto files give them |
| nesting of messages | `src/compiler/parser.zig` | caught | nesting is bounded |
| nesting of option values | `src/compiler/parser.zig` | caught | nesting is bounded |
| import cycles | `src/compiler/link.zig` | caught | files that protoc 37.1 refuses too |
| the length of names | `src/compiler/link.zig` | caught | names are bounded |
| import paths stay below the roots | `src/compiler/link.zig` | caught | files that protoc 37.1 refuses too |
| 19000 to 19999 are reserved | `src/compiler/check.zig` | caught | files that protoc 37.1 refuses too |
| reserved names | `src/compiler/check.zig` | caught | files that protoc 37.1 refuses too |
| imports are numbered per file | `src/compiler/generate.zig` | caught | the generated files in src/google are what the generator writes |
| options in protoc's order | `src/compiler/strip.zig` | caught | descriptors equal protoc's, octet for octet |
| 17 digits where 15 are not enough | `src/compiler/float.zig` | caught | defaults of floating-point fields, as C's %g has them |
| gRPC: the length of a message | `src/grpc/channel.zig` | caught | requests that are refused; answers that are not what they should be |
| gRPC: compressed messages are refused | `src/grpc/channel.zig` | caught | requests that are refused; answers that are not what they should be |
| gRPC: a message cut off is an error | `src/grpc/channel.zig` | caught | requests that are refused; answers that are not what they should be |
| gRPC: what all calls hold together | `src/grpc/channel.zig` | caught | what is received and not taken is bounded for all calls together |
| gRPC: messages that wait hold up the sender | `src/grpc/channel.zig` | caught | client and server, whole and in random pieces; a silent connection: a sign of life is asked for, and one without calls is closed; a client that does not read: memory stays bounded; open calls that wait hold little, whatever they sent before; a long message and a part of the next; over TCP, until told to stop; PROTOCOL-HTTP2.md: the octets of a message and the fields around it; requests that are refused; answers that are not what they should be; responses before an error are given out first |
| gRPC: memory is given back | `src/grpc/channel.zig` | caught | open calls that wait hold little, whatever they sent before; a long message and a part of the next; a request that was answered at once gives its memory back, though nobody reads the answer; a client whose caller takes one message, or cancels, keeps no more than is there |
| gRPC: the part of a message at hand stays | `src/grpc/channel.zig` | caught | a long message and a part of the next |
| gRPC: a slow record does not hold up deadlines | `src/grpc/stream.zig` | caught | TLS: a record that comes in drops does not hold up its reader |
| gRPC: a handled request is given back while its answer waits | `src/grpc/server.zig` | caught | a request that was answered at once gives its memory back, though nobody reads the answer |
| gRPC: a response taken is given back | `src/grpc/client.zig` | caught | a client whose caller takes one message, or cancels, keeps no more than is there |
| gRPC: requests cancelled are given back | `src/grpc/client.zig` | caught | a client whose caller takes one message, or cancels, keeps no more than is there |
| gRPC: the server hears its client between parts | `src/grpc/server.zig` | caught | a server that always has more to send hears the client and stops when told |
| gRPC: stop is seen while sending | `src/grpc/server.zig` | caught | a server that always has more to send hears the client and stops when told |
| gRPC: a peer that takes nothing is given up | `src/grpc/stream.zig` | caught | the run ends (crash or no end) |
| gRPC: writing never waits | `src/grpc/stream.zig` | caught | the run ends (crash or no end) |
| gRPC: records not sent are known | `src/grpc/stream.zig` | caught | TLS: what a slow peer has not taken goes out later, in order |
| gRPC: no more is read while answers wait | `src/grpc/channel.zig` | caught | a client that does not read: memory stays bounded; a server that always has more to send hears the client and stops when told |
| gRPC: only POST | `src/grpc/channel.zig` | caught | requests that are refused |
| gRPC: the server keeps the deadline | `src/grpc/channel.zig` | caught | requests that are refused |
| gRPC: no status is not OK | `src/grpc/channel.zig` | caught | answers that are not what they should be |
| gRPC: GOAWAY ends calls the server has not seen | `src/grpc/channel.zig` | caught | GOAWAY: calls that the server saw go on, later ones are over |
| gRPC: one request for a unary method | `src/grpc/server.zig` | caught | requests that are refused |
| gRPC: a unary request waits undecoded | `src/grpc/server.zig` | caught | open calls that wait hold little, whatever they sent before |
| gRPC: answers that nobody reads | `src/grpc/server.zig` | caught | a client that begins calls and does not read how they end is given up |
| gRPC: a connection given up hears nothing | `src/grpc/channel.zig` | caught | a client that begins calls and does not read how they end is given up |
| gRPC: a silent connection is given up | `src/grpc/server.zig` | caught | the run ends (crash or no end) |
| gRPC: one response for a unary method | `src/grpc/client.zig` | caught | answers that are not what they should be |
| gRPC: metadata cannot break out of its field | `src/grpc/metadata.zig` | caught | binary metadata, padded or not, several in one field |
| gRPC: names that are reserved | `src/grpc/metadata.zig` | caught | binary metadata, padded or not, several in one field |
| gRPC: the count of metadata | `src/grpc/metadata.zig` | caught | binary metadata, padded or not, several in one field |
