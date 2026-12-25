//! std's hash maps mark a removed entry instead of freeing its slot, and only growing clears the
//! marks. A table that loses entries as fast as it gains them never grows, and every search
//! for an absent key ends up walking all of it.

/// Call after removing `n` entries. `gone` counts those since the last rehash, which costs a
/// fixed number of steps per removal.
pub fn removed(map: anytype, gone: *u32, n: u32, ctx: anytype) void {
    gone.* +|= n;
    if (map.capacity() == 0 or gone.* <= map.capacity() / 4) return;
    map.rehash(ctx);
    gone.* = 0;
}
