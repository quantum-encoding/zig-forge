//! A bound on what one picture may cost, whatever it asks for.

pub const Work = struct {
    left: u64,

    /// One unit is roughly a nanosecond or two: a pixel blended, an edge crossed.
    pub fn spend(w: *Work, n: u64) error{TooComplex}!void {
        if (n > w.left) {
            w.left = 0;
            return error.TooComplex;
        }
        w.left -= n;
    }
};
