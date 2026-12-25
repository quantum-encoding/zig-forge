#!/bin/sh
# Writes src/google again, with the generator in this tree. Twice, because the generator is
# built from those files.
set -eu
cd "$(dirname "$0")/.."
for _ in 1 2; do
    "${ZIG:-zig}" build
    zig-out/bin/zprotoc -Iprotos --inside_library --zig_out=zig-out/google \
        $(cd protos && find google -name '*.proto' | sort)
    for f in zig-out/google/google/protobuf/*.pb.zig; do
        mv "$f" src/google/protobuf/
    done
done
