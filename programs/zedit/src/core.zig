//! The editor's core: no operating system calls, no libc, allocators passed in. Compiles for
//! a freestanding target (`zig build freestanding`).

pub const utf8 = @import("utf8.zig");
pub const unicode = @import("unicode.zig");
pub const text = @import("text.zig");
pub const document = @import("document.zig");
pub const regex = @import("regex.zig");
pub const fs = @import("fs.zig");
pub const save = @import("save.zig");
pub const journal = @import("journal.zig");
pub const syntax = @import("syntax.zig");
pub const search = @import("search.zig");

pub const Text = text.Text;
pub const Document = document.Document;
pub const Selection = document.Selection;
