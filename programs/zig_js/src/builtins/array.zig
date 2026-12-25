//! Array construction helpers and Array.prototype.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const function = @import("function.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Object = obj.Object;
const Call = obj.Call;
const Value = v.Value;
const Error = v.Error;

/// Push onto an array this engine just made (no setters or holes to respect).
pub fn append(rt: *Runtime, a: *Object, x: Value) Error!void {
    if (a.array_len == std.math.maxInt(u32)) return rt.throwRange("Invalid array length", .{});
    try a.put(rt, .{ .index = a.array_len }, x, .all);
}
