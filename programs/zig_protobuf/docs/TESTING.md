# How zig_protobuf is tested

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
| `tools/codec.py` | Google's Python runtime (upb), protobuf 7.37.1, on 26 December | 1.6 million random and damaged messages and 2.9 million JSON texts: both accept or both refuse, and read the same, but for what [AUDIT.md](../AUDIT.md) lists |
| `tools/grpc_interop.sh` | the interoperability tests of grpc-go 1.86.0, its client with our server, our client with its server, over TCP and TLS 1.3 | all pass: 16 tests of its client, 14 of ours and one with 50 calls at once |
| `grpc-fuzz` | itself: limits and counts hold after each step | 61,000 conversations with a peer that says anything, half of them in a build without safety checks |

`tools/differential.py` leaves out one difference on purpose: protoc accepts `= -{ ... }` as
the value of an option and forgets the minus sign; `zprotoc` refuses it.

`grpc-attack`, of `zig build fuzz`, measures what a client can cost a server on purpose. Someone other
than the author has audited this program: [AUDIT.md](../AUDIT.md).

`src/google` is generated from `protos` by `tools/regenerate.sh`, and a test compares the two.
`protos/README.md` has the sources and checksums of Google's files.
