//! The Zigix Z that moves while a password is checked. It needs zraster and nothing of the compositor, so that
//! the engine's pictures of it (programs/zplay/examples/logo) are of the same pieces in the same places.

pub const motion = @import("motion.zig");
pub const shape = @import("shape.zig");
pub const room = @import("room.zig");
pub const Glow = @import("glow.zig").Glow;
pub const Flat = @import("flat.zig").Flat;
pub const Mark = @import("mark.zig").Mark;
pub const Welcome = @import("mark.zig").Welcome;

test {
    _ = motion;
    _ = room;
    _ = @import("mark.zig");
}
