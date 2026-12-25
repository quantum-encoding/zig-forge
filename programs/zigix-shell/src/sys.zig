//! What the shell needs from the operating system, as a table of functions the embedder
//! supplies. The core never makes a system call itself, so it compiles for a freestanding
//! target; `posix.zig` is the table for Linux, Zigix and macOS.

pub const Pid = i32;
pub const Fd = i32;

pub const Error = error{
    Perm,
    NoEnt,
    Srch,
    Intr,
    Io,
    TooBig,
    NoExec,
    BadFd,
    Child,
    Again,
    NoMem,
    Access,
    Exist,
    NotDir,
    IsDir,
    Inval,
    MFile,
    NotTty,
    TextBusy,
    FBig,
    NoSpace,
    ROFs,
    Pipe,
    Range,
    NameTooLong,
    Loop,
    Other,
};

pub fn message(e: anyerror) []const u8 {
    return switch (e) {
        error.Perm => "Operation not permitted",
        error.NoEnt => "No such file or directory",
        error.Srch => "No such process",
        error.Intr => "Interrupted system call",
        error.Io => "I/O error",
        error.TooBig => "Argument list too long",
        error.NoExec => "Exec format error",
        error.BadFd => "Bad file descriptor",
        error.Child => "No child processes",
        error.Again => "Resource temporarily unavailable",
        error.NoMem, error.OutOfMemory => "Out of memory",
        error.Access => "Permission denied",
        error.Exist => "File exists",
        error.NotDir => "Not a directory",
        error.IsDir => "Is a directory",
        error.Inval => "Invalid argument",
        error.MFile => "Too many open files",
        error.NotTty => "Not a tty",
        error.TextBusy => "Text file busy",
        error.FBig => "File too large",
        error.NoSpace => "No space left on device",
        error.ROFs => "Read-only file system",
        error.Pipe => "Broken pipe",
        error.Range => "Result out of range",
        error.NameTooLong => "File name too long",
        error.Loop => "Too many levels of symbolic links",
        else => "Error",
    };
}

pub const Open = struct {
    read: bool = true,
    write: bool = false,
    create: bool = false,
    truncate: bool = false,
    append: bool = false,
    exclusive: bool = false,
    cloexec: bool = false,
    noctty: bool = false,
    directory: bool = false,
};

pub const FdMode = struct { read: bool, write: bool };

pub const Kind = enum { file, dir, char, block, fifo, link, socket, unknown };

pub const Stat = struct {
    kind: Kind,
    mode: u32,
    size: u64,
    dev: u64,
    ino: u64,
    uid: u32,
    gid: u32,
    mtime_s: i64,
    mtime_ns: i64,
};

/// How a child changed: it ended, a signal ended it, it stopped, or it went on.
pub const Status = union(enum) {
    exited: u8,
    signaled: struct { sig: u8, core: bool },
    stopped: u8,
    continued,

    /// `$?` for this change.
    pub fn code(s: Status) u8 {
        return switch (s) {
            .exited => |c| c,
            .signaled => |x| 128 +| x.sig,
            .stopped => |x| 128 +| x,
            .continued => 0,
        };
    }
};

pub const Wait = struct { pid: Pid, status: Status };

pub const Action = enum { default, ignore, catch_it };

pub const Signal = struct { num: u8, name: []const u8 };

/// Signal numbers differ between systems.
pub const Numbers = struct {
    int: u8,
    quit: u8,
    term: u8,
    hup: u8,
    pipe: u8,
    kill: u8,
    stop: u8,
    cont: u8,
    chld: u8,
    tstp: u8,
    ttin: u8,
    ttou: u8,
    winch: u8,
};

pub const Winsize = struct { rows: u16, cols: u16 };

/// CPU times in clock ticks of 1/100 s.
pub const Times = struct { user: u64, system: u64, child_user: u64, child_system: u64 };

pub const Limit = struct { soft: ?u64, hard: ?u64 };

pub const max_signal = 65;

/// Set by the signal handler, cleared by the shell between commands.
pub var pending: [max_signal]bool = @splat(false);
pub var any_pending: bool = false;

pub fn note(sig: usize) void {
    if (sig < max_signal) {
        @as(*volatile bool, &pending[sig]).* = true;
        @as(*volatile bool, &any_pending).* = true;
    }
}

pub const Sys = struct {
    signals: []const Signal,
    n: Numbers,

    read: *const fn (Fd, []u8) Error!usize,
    write: *const fn (Fd, []const u8) Error!usize,
    open: *const fn ([:0]const u8, Open, u32) Error!Fd,
    close: *const fn (Fd) void,
    dup2: *const fn (Fd, Fd) Error!void,
    /// A copy of the descriptor numbered `min` or higher, closed on exec.
    dupHigh: *const fn (Fd, Fd) Error!Fd,
    setCloexec: *const fn (Fd, bool) void,
    /// Whether the descriptor is open, and closed on exec.
    fdCloexec: *const fn (Fd) Error!bool,
    fdMode: *const fn (Fd) Error!FdMode,
    pipe: *const fn () Error![2]Fd,
    /// Move the offset relative to where it is.
    seekBy: *const fn (Fd, i64) Error!void,
    isatty: *const fn (Fd) bool,

    fork: *const fn () Error!Pid,
    exec: *const fn ([:0]const u8, [*:null]const ?[*:0]const u8, [*:null]const ?[*:0]const u8) Error,
    exit: *const fn (u8) noreturn,
    /// null: no child has changed (only with `nohang`).
    wait: *const fn (nohang: bool, stopped: bool) Error!?Wait,
    getpid: *const fn () Pid,
    getppid: *const fn () Pid,
    getuid: *const fn (effective: bool) u32,
    getgid: *const fn (effective: bool) u32,
    getpgrp: *const fn () Pid,
    setpgid: *const fn (Pid, Pid) Error!void,
    tcgetpgrp: *const fn (Fd) Error!Pid,
    tcsetpgrp: *const fn (Fd, Pid) Error!void,

    kill: *const fn (Pid, u8) Error!void,
    /// The action in force before.
    sigaction: *const fn (u8, Action) Error!Action,
    /// The action in force, left as it is.
    sigQuery: *const fn (u8) Error!Action,
    /// Block every catchable signal, or allow them all again.
    sigBlock: *const fn (bool) void,
    /// Sleep until a signal is delivered; called with signals blocked.
    sigSuspend: *const fn () void,

    chdir: *const fn ([:0]const u8) Error!void,
    getcwd: *const fn ([]u8) Error![]const u8,
    stat: *const fn ([:0]const u8, follow: bool) Error!Stat,
    fstat: *const fn (Fd) Error!Stat,
    /// Permission check with the effective ids; mode is r=4 w=2 x=1.
    access: *const fn ([:0]const u8, u3) bool,
    umask: *const fn (u32) u32,
    /// Call `each` with every name in the directory. It returns false to stop.
    listDir: *const fn ([:0]const u8, *anyopaque, *const fn (*anyopaque, []const u8) bool) Error!void,
    unlink: *const fn ([:0]const u8) void,
    /// The user's home directory, from the account database.
    homeOf: *const fn ([]const u8, []u8) ?[]const u8,

    times: *const fn () Times,
    /// Seconds since 1970.
    now: *const fn () i64,
    getLimit: *const fn (which: u8) Error!Limit,
    setLimit: *const fn (which: u8, Limit) Error!void,

    /// Raw mode for the line editor: on saves the settings, off restores them.
    rawMode: *const fn (Fd, bool) Error!void,
    /// Terminal settings a stopped or finished job may have left changed.
    saveTty: *const fn (Fd) void,
    restoreTty: *const fn (Fd) void,
    winsize: *const fn (Fd) ?Winsize,
    /// Whether input is there within `ms`; false also when a signal arrived.
    poll: *const fn (Fd, ms: i32) bool,
    /// With signals blocked: let them through and wait until there is something to read or one
    /// has come.
    waitRead: *const fn (Fd) void,
};

/// ulimit's letters, what each counts in, and what it is.
pub const Resource = struct { letter: u8, unit: u32, name: []const u8 };
pub const resources = [_]Resource{
    .{ .letter = 't', .unit = 1, .name = "time(seconds)" },
    .{ .letter = 'f', .unit = 512, .name = "file(blocks)" },
    .{ .letter = 'd', .unit = 1024, .name = "data(kbytes)" },
    .{ .letter = 's', .unit = 1024, .name = "stack(kbytes)" },
    .{ .letter = 'c', .unit = 512, .name = "coredump(blocks)" },
    .{ .letter = 'm', .unit = 1024, .name = "memory(kbytes)" },
    .{ .letter = 'l', .unit = 1024, .name = "locked memory(kbytes)" },
    .{ .letter = 'p', .unit = 1, .name = "process" },
    .{ .letter = 'n', .unit = 1, .name = "nofiles" },
    .{ .letter = 'v', .unit = 1024, .name = "vmemory(kbytes)" },
};
