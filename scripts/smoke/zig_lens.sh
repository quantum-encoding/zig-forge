# JSON that Python reads; --strict fails on a shell child and passes a clean file
$OUT/bin/zig-lens $SRC/src --format json --output o.json; python3 -c 'import json;assert json.load(open("o.json"))'
mkdir ok; echo 'pub fn f() u8 { return 1; }' > ok/a.zig; $OUT/bin/zig-lens --strict ok
mkdir bad; printf 'const std = @import("std");\npub fn f(a: std.mem.Allocator, s: []const u8) void {\n    const token = s;\n    _ = std.mem.eql(u8, token, "x");\n    var c = std.process.Child.init(&.{ "/bin/sh", "-c", s }, a);\n    _ = &c;\n}\n' > bad/a.zig
code=0; $OUT/bin/zig-lens --strict bad || code=$?; [ $code = 2 ]
