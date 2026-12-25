//! Forces analysis of the core's entry points for the freestanding targets (build.zig).
const zfw = @import("root.zig");

comptime {
    _ = &zfw.compile;
    _ = &zfw.lang.write;
    _ = &zfw.Firewall.init;
    _ = &zfw.Firewall.load;
    _ = &zfw.Firewall.filter;
    _ = &zfw.Firewall.explain;
    _ = &zfw.Firewall.tick;
    _ = &zfw.describe.writeExplanation;
    _ = &zfw.describe.writeStatus;
    _ = &zfw.describe.writeRules;
    _ = &zfw.Memory(.{}).storage;
}
