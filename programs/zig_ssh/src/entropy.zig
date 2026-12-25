//! Randomness comes from the caller. It must be fit for making keys, and it must not fail:
//! a source that cannot deliver has to stop the program.

pub const Entropy = struct {
    context: ?*anyopaque = null,
    fillFn: *const fn (?*anyopaque, []u8) void,

    pub fn fill(e: Entropy, out: []u8) void {
        e.fillFn(e.context, out);
    }
};
