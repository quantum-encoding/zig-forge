#!/bin/bash
# objects.sh [SUFFIX]: compile vectors/objects with clang, "-22" behind its name for SUFFIX.
set -euo pipefail
cd "$(dirname "$0")/../vectors/objects"
S="${1:-}"
C="clang$S -target bpf -g -O2 -mcpu=v3 -Wall -Wno-unused -fdebug-compilation-dir=."
$C -c demo.bpf.c -o demo.bpf.o
$C -c core.bpf.c -o core.bpf.o
$C -c live.bpf.c -o live.bpf.o
$C -c target.c -o target.o
for f in *.o; do "llvm-strip$S" -g "$f"; done
sha256sum *.o
