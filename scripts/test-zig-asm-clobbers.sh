#!/usr/bin/env bash
# A register that inline assembly says it overwrites holds nothing across it, whatever LLVM
# calls that register: looked up in the machine code.
#
#   scripts/test-zig-asm-clobbers.sh [zig]          # std's switch between stacks, mended by
#                                                   # zig-0.17.0-fiber-clobbers.patch; default:
#                                                   # the forge toolchain
#     --compiler     also what the compiler hands to LLVM: fails with every official 0.17,
#                    needs a compiler built with zig-0.17.0-asm-clobbers.patch
#     --lower <zig>  the first Zig writes LLVM IR, this one makes machine code of it (for a
#                    compiler built without LLVM)
#
# Each probe of the compiler overwrites one register, in a function that has to give it back to
# its caller. So there is a load of that register after the assembly, or the clobber was lost.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
zig="" lower="" compiler=0
while [ $# -gt 0 ]; do
  case "$1" in
    --compiler) compiler=1; shift ;;
    --lower) lower="${2:?--lower needs a zig}"; shift 2 ;;
    -h | --help) sed -n '2,17p' "$0"; exit 0 ;;
    *) zig="$1"; shift ;;
  esac
done
if [ -z "$zig" ]; then
  # shellcheck source=zig-toolchain.sh
  . "$HERE/zig-toolchain.sh"
  zig="$(forge_zig_resolve)" || { echo "error: no Zig" >&2; exit 1; }
fi
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export ZIG_GLOBAL_CACHE_DIR="$work/g"
bad=0 n=0

assembly() { # <target> <name>: $work/<name>.zig to $work/<name>.s
  if [ -n "$lower" ]; then
    "$zig" build-obj "$work/$2.zig" -target "$1" -OReleaseFast -fomit-frame-pointer -fstrip -fllvm \
      --cache-dir "$work/c" -fno-emit-bin --verbose-llvm-ir="$work/$2.ll"
    "$lower" cc -target "$1" -O2 -fomit-frame-pointer -w -S "$work/$2.ll" -o "$work/$2.s"
  else
    "$zig" build-obj "$work/$2.zig" -target "$1" -OReleaseFast -fomit-frame-pointer -fstrip -fllvm \
      --cache-dir "$work/c" -fno-emit-bin -femit-asm="$work/$2.s"
  fi
}
probe() { # <target> <clobber> <instruction that overwrites it> <what loads it again>
  local name="p$n"
  n=$((n + 1))
  cat >"$work/$name.zig" <<Z
export fn probe(a: usize) usize {
    asm volatile ("$3" ::: .{ .$2 = true });
    return a;
}
Z
  assembly "$1" "$name"
  # What follows the assembly, by LLVM's mark of its end.
  if awk 'seen { print } /NO_APP|InlineAsm End/ { seen = 1 }' "$work/$name.s" | grep -Eq "$4"; then
    echo "ok    $1 .$2"
  else
    echo "FAIL  $1 .$2: nothing brings the register back after the assembly" >&2
    bad=1
  fi
}
# std's own switch between two stacks: a value that is needed after it is on the stack meanwhile.
# With every other register overwritten, x18 or x30 is where LLVM would keep it.
cat >"$work/switch.zig" <<'Z'
const fiber = @import("std").Io.fiber;
export fn across(s: *const fiber.Switch, a: usize) usize {
    _ = fiber.contextSwitch(s);
    return a;
}
Z
kept() { # <target> <register>: it is read after the switch before anything has loaded it
  n=$((n + 1))
  if awk -v r="$2" '/NO_APP|InlineAsm End/ { seen = 1; next }
          !seen || $1 ~ /^[.;\/]/ || $1 ~ /:$/ { next }
          $1 ~ /^ld/ && $0 ~ r { exit }
          $0 ~ r { bad = 1; exit }
          $1 == "ret" { bad = r == "x30"; exit }
          END { exit !(bad || !seen) }' "$work/switch.s"; then
    echo "FAIL  $1 std.Io.fiber.contextSwitch: $2 is used as if the other side had left it alone" >&2
    bad=1
  else
    echo "ok    $1 std.Io.fiber.contextSwitch, $2"
  fi
}
for t in aarch64-linux-musl aarch64-freestanding aarch64-macos; do
  assembly "$t" switch
  kept "$t" x30
  kept "$t" x18
done

if [ "$compiler" = 1 ]; then
  A64_LOAD='^[[:space:]]+ld(r|p)[[:space:]].*'
  for t in aarch64-linux-musl aarch64-macos aarch64-freestanding; do
    probe "$t" x30 "movz x30, #7" "${A64_LOAD}x30"
    probe "$t" x19 "movz x19, #7" "${A64_LOAD}x19"
  done
  probe aarch64-linux-musl x29 "movz x29, #7" "${A64_LOAD}x29"
  probe arm-linux-musleabihf r14 "mvn r14, #7" '^[[:space:]]+(pop|ldr|ldm).*(lr|pc)'
  probe arm-linux-musleabihf r5 "mvn r5, #7" '^[[:space:]]+(pop|ldr|ldm).*r5'
  probe x86_64-linux-musl rbx "movabsq \$7, %%rbx" '^[[:space:]]+popq?[[:space:]]+%?rbx'
  probe x86_64-linux-musl rbp "movabsq \$7, %%rbp" '^[[:space:]]+popq?[[:space:]]+%?rbp'
  probe riscv64-linux-musl x1 "lui x1, 7" '^[[:space:]]+ld[[:space:]]+ra'
  probe riscv64-linux-musl s1 "lui s1, 7" '^[[:space:]]+ld[[:space:]]+s1'
fi
[ "$bad" = 0 ] && echo "ok    $n checks" || exit 1
