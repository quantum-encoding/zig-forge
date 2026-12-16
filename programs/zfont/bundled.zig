//! The bundled fonts (fonts/FONTS.md), embedded. Each is checked at compile time to be a
//! static TrueType instance; anything else fails the build.

const static_check = @import("static_check");

/// Inter 4.1 Regular: the UI sans.
pub const inter_regular: []const u8 = @embedFile("fonts/Inter-Regular.ttf");
/// JetBrains Mono 2.304 Regular: the monospace.
pub const jetbrains_mono_regular: []const u8 = @embedFile("fonts/JetBrainsMono-Regular.ttf");

comptime {
    @setEvalBranchQuota(100_000);
    static_check.require(inter_regular) catch |e| @compileError("fonts/Inter-Regular.ttf: " ++ @errorName(e));
    static_check.require(jetbrains_mono_regular) catch |e| @compileError("fonts/JetBrainsMono-Regular.ttf: " ++ @errorName(e));
}
