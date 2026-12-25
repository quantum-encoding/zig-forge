//! A POSIX shell: the language, the built-ins, job control and a line editor. Everything but
//! `posix` is free of operating-system calls; the embedder supplies a `Sys`.
pub const sys = @import("sys.zig");
pub const mem = @import("mem.zig");
pub const ast = @import("ast.zig");
pub const parser = @import("parser.zig");
pub const pattern = @import("pattern.zig");
pub const arith = @import("arith.zig");
pub const expand = @import("expand.zig");
pub const shell = @import("shell.zig");
pub const jobs = @import("jobs.zig");
pub const builtins = @import("builtins.zig");
pub const utils = @import("utils.zig");
pub const history = @import("history.zig");
pub const edit = @import("edit.zig");
pub const complete = @import("complete.zig");
pub const startup = @import("startup.zig");
pub const posix = @import("posix.zig");
pub const Shell = shell.Shell;

test {
    _ = mem;
    _ = pattern;
    _ = arith;
    _ = parser;
    _ = edit;
}
