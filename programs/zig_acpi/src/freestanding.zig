//! Forces analysis of the whole library for the freestanding targets (build.zig).
const acpi = @import("root.zig");

comptime {
    _ = &acpi.Interpreter.init;
    _ = &acpi.Interpreter.deinit;
    _ = &acpi.Interpreter.load;
    _ = &acpi.namespace.Namespace.walk;
}
