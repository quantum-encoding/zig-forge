//! Heap environments: captured variables, `with` objects, and the variables a sloppy direct
//! eval adds to a running function.
const heap = @import("heap.zig");
const Value = @import("value.zig").Value;
const Object = @import("object.zig").Object;
const bytecode = @import("bytecode.zig");

pub const Env = struct {
    cell: heap.Cell,
    parent: ?*Env,
    /// Names of the slots, for lookups the compiler could not resolve. Owned by `code`.
    info: ?*const bytecode.ScopeInfo,
    code: ?*bytecode.Code,
    slots: []Value,
    /// `with`: the binding object. Function scopes with a sloppy direct eval: the object
    /// holding variables eval declared, created on demand.
    object: ?*Object = null,
    with: bool = false,
};
