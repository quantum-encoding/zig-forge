//! ACPI bytecode (AML): tables, and the names that they make. See README.md.
pub const table = @import("table.zig");
pub const code = @import("code.zig");
pub const namespace = @import("namespace.zig");
pub const Value = @import("value.zig").Value;
pub const Memory = @import("memory.zig").Memory;
const interpreter = @import("interpreter.zig");
pub const Interpreter = interpreter.Interpreter;
pub const Limits = interpreter.Limits;
pub const Problem = interpreter.Problem;
pub const Error = interpreter.Error;
