//! zig_js: an embeddable JavaScript engine.
pub const Runtime = @import("runtime.zig").Runtime;
pub const Options = @import("runtime.zig").Options;
pub const Host = @import("runtime.zig").Host;
pub const lineColumn = @import("runtime.zig").lineColumn;
pub const Value = @import("value.zig").Value;
pub const Attr = @import("value.zig").Attr;
pub const Error = @import("value.zig").Error;
pub const Object = @import("object.zig").Object;
pub const Call = @import("object.zig").Call;
pub const NativeFn = @import("object.zig").NativeFn;
pub const HostClass = @import("object.zig").HostClass;
pub const Exotic = @import("object.zig").Exotic;
pub const Key = @import("value.zig").Key;
pub const Prop = @import("value.zig").Prop;
pub const Heap = @import("heap.zig").Heap;
pub const Cell = @import("heap.zig").Cell;
pub const Realm = @import("realm.zig").Realm;
pub const Module = @import("module.zig").Module;
pub const string = @import("string.zig");
pub const number = @import("number.zig");
pub const function = @import("builtins/function.zig");
pub const module = @import("module.zig");
pub const object = @import("object.zig");
pub const regexp = @import("builtins/regexp.zig");
pub const promise = @import("builtins/promise.zig");
pub const array = @import("builtins/array.zig");
pub const setup = @import("builtins/setup.zig");
pub const binary = @import("builtins/binary.zig");
pub const typed_array = @import("builtins/typed_array.zig");
pub const compiler = @import("compiler.zig");
pub const vm = @import("vm.zig");
/// For test programs: an allocator that makes a use after free trap.
pub const testing = @import("poison.zig");

/// Run a script in the current realm and return its completion value, pinned to the current
/// `enter`/`leave` bracket.
pub fn evalScript(rt: *Runtime, source: []const u8) Error!Value {
    const s = try string.fromUtf8(rt, source);
    return runScript(rt, try compiler.compile(rt, s, .{}));
}

/// Run a compiled script. `this` at the top level is the global object, strict or not.
pub fn runScript(rt: *Runtime, code: *@import("bytecode.zig").Code) Error!Value {
    const f = try vm.newClosure(rt, code, null);
    return rt.call(.{ .object = f }, .{ .object = rt.realm.global_this }, &.{});
}

test {
    _ = @import("unicode.zig");
    _ = @import("tests.zig");
    _ = @import("hostile_tests.zig");
    _ = @import("host_tests.zig");
    _ = @import("intl/tests.zig");
    _ = @import("intl/zone.zig");
}
