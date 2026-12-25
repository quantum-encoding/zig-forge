# compiles a function to assembly and to LLVM IR
printf 'export fn add(a: u32, b: u32) u32 {\n    return a +%% b;\n}\n' > a.zig; export PATH=$(dirname $ZIG):$PATH
$OUT/bin/zig2asm a.zig -o a.s; grep -q add a.s; $OUT/bin/zig2asm --emit llvm-ir a.zig -o a.ll; grep -q 'define.*add' a.ll
