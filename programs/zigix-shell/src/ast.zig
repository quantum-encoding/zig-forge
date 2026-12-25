//! The syntax tree. Everything in it belongs to its Program's arena.
const std = @import("std");

pub const Word = []const Part;

pub const Part = union(enum) {
    /// Unquoted literal text: may hold pattern characters.
    lit: []const u8,
    /// Quoted text, quotes removed. Empty for "" and ''.
    quoted: []const u8,
    /// ~ or ~user.
    tilde: []const u8,
    param: *const Param,
    cmdsub: *const CmdSub,
    arith: Arith,
};

pub const Param = struct {
    pub const Op = enum { none, length, minus, plus, assign, question, prefix_min, prefix_max, suffix_min, suffix_max, bad };
    name: []const u8,
    op: Op = .none,
    colon: bool = false,
    word: Word = &.{},
    /// Inside double quotes.
    quoted: bool = false,
};

pub const CmdSub = struct {
    /// An `alias_gen` that is never current: the source is always read again.
    pub const stale = ~@as(u32, 0);
    body: *Program,
    /// The source, when it can be read again: aliases may differ when it runs.
    text: ?[]const u8,
    alias_gen: u32,
    line: u32,
    quoted: bool,
};

pub const Arith = struct { word: Word, quoted: bool };

pub const Heredoc = struct { body: Word };

pub const Redir = struct {
    pub const Op = enum { in, out, append, clobber, rdwr, dup_in, dup_out, heredoc };
    /// -1: the operator's own (0 or 1).
    fd: i32,
    op: Op,
    target: Word,
    doc: ?*Heredoc = null,

    pub fn target_fd(r: Redir) i32 {
        if (r.fd >= 0) return r.fd;
        return switch (r.op) {
            .in, .dup_in, .rdwr, .heredoc => 0,
            else => 1,
        };
    }
};

pub const Assign = struct { name: []const u8, value: Word };

pub const Arg = struct {
    word: Word,
    /// `name=value` given to a declaration utility: neither split nor globbed.
    decl: bool = false,
};

pub const Simple = struct {
    assigns: []const Assign,
    args: []const Arg,
    redirs: []const Redir,
    line: u32,
};

pub const CaseItem = struct {
    patterns: []const Word,
    body: ?*const Node,
    fallthrough: bool,
};

/// Whether expanding a word can change a variable: ${x=y} or arithmetic.
pub fn mayAssign(w: Word) bool {
    for (w) |p| switch (p) {
        .arith => return true,
        .param => |x| if (x.op == .assign or mayAssign(x.word)) return true,
        else => {},
    };
    return false;
}

/// Where a command stands in Program.text, for `jobs`.
pub const Span = struct { start: u32, end: u32 };

pub const Item = struct { node: *const Node, background: bool, span: Span };

/// `&& node` or `|| node`.
pub const Link = struct { is_and: bool, node: *const Node };

pub const Node = union(enum) {
    simple: Simple,
    pipeline: struct { cmds: []const *const Node, negate: bool, span: Span },
    and_or: struct { first: *const Node, rest: []const Link },
    list: []const Item,
    subshell: Compound,
    brace: Compound,
    /// Redirections on any other compound command.
    redirected: Compound,
    @"if": struct { cond: *const Node, then: *const Node, @"else": ?*const Node },
    loop: struct { cond: *const Node, body: *const Node, until: bool },
    @"for": struct { name: []const u8, words: ?[]const Word, body: *const Node, line: u32 },
    case: struct { word: Word, items: []const CaseItem, line: u32 },
    function: struct { name: []const u8, body: *const Node },

    pub const Compound = struct { body: *const Node, redirs: []const Redir, line: u32 };
};

/// A parsed piece of input and the arena it lives in. Functions defined by it keep it.
pub const Program = struct {
    arena: std.heap.ArenaAllocator,
    refs: u32 = 1,
    root: ?*const Node = null,
    text: []const u8 = "",
    /// Set for the body of a command substitution, which lives in its parent's arena.
    nested: bool = false,

    pub fn create(gpa: std.mem.Allocator) !*Program {
        const p = try gpa.create(Program);
        p.* = .{ .arena = .init(gpa) };
        return p;
    }
    pub fn retain(p: *Program) *Program {
        p.refs += 1;
        return p;
    }
    pub fn release(p: *Program, gpa: std.mem.Allocator) void {
        p.refs -= 1;
        if (p.refs > 0) return;
        p.arena.deinit();
        gpa.destroy(p);
    }
};

pub fn isName(s: []const u8) bool {
    if (s.len == 0 or !nameStart(s[0])) return false;
    for (s) |c| if (!nameChar(c)) return false;
    return true;
}
pub fn nameStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}
pub fn nameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}
