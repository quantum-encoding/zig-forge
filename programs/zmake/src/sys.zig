//! What make needs from the operating system, as a table of functions the embedder supplies.
//! The core makes no system call itself, so it compiles for a freestanding target and the
//! fuzzer runs it on a system that does nothing; `posix.zig` is the table for Linux, Zigix
//! and macOS.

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
    TextBusy,
    FBig,
    NoSpace,
    ROFs,
    Pipe,
    NameTooLong,
    Loop,
    NoSys,
    Other,
};

pub fn message(e: anyerror) []const u8 {
    return switch (e) {
        error.Perm => "Operation not permitted",
        error.NoEnt => "No such file or directory",
        error.Srch => "No such process",
        error.Intr => "Interrupted system call",
        error.Io => "Input/output error",
        error.TooBig => "Argument list too long",
        error.NoExec => "Exec format error",
        error.BadFd => "Bad file descriptor",
        error.Child => "No child processes",
        error.Again => "Resource temporarily unavailable",
        error.NoMem, error.OutOfMemory => "Cannot allocate memory",
        error.Access => "Permission denied",
        error.Exist => "File exists",
        error.NotDir => "Not a directory",
        error.IsDir => "Is a directory",
        error.Inval => "Invalid argument",
        error.MFile => "Too many open files",
        error.TextBusy => "Text file busy",
        error.FBig => "File too large",
        error.NoSpace => "No space left on device",
        error.ROFs => "Read-only file system",
        error.Pipe => "Broken pipe",
        error.NameTooLong => "File name too long",
        error.Loop => "Too many levels of symbolic links",
        error.NoSys => "Function not implemented",
        else => "Unknown error",
    };
}

pub const Open = struct {
    read: bool = true,
    write: bool = false,
    create: bool = false,
    truncate: bool = false,
    append: bool = false,
    exclusive: bool = false,
    nonblock: bool = false,
};

pub const Kind = enum { file, dir, char, block, fifo, link, socket, unknown };

pub const Stat = struct {
    kind: Kind,
    mode: u32,
    size: u64,
    dev: u64,
    ino: u64,
    /// Nanoseconds since 1970.
    mtime: i64,
};

pub const Status = union(enum) {
    exited: u8,
    signaled: struct { sig: u8, core: bool },
};

pub const Wait = struct { pid: Pid, status: Status };

pub const Spawn = struct {
    argv: [:null]const ?[*:0]const u8,
    envp: [:null]const ?[*:0]const u8,
    /// Files to run, tried in this order.
    paths: []const [:0]const u8,
    /// Runs a file that is executable but of no format the system knows.
    shell: [:0]const u8,
    stdin: Fd = 0,
    stdout: Fd = 1,
    stderr: Fd = 2,
    /// Descriptors the child keeps although they are closed on exec elsewhere.
    keep: [2]Fd = .{ -1, -1 },
};

/// Set by the handler of a signal that ends the program.
pub var fatal_signal: u8 = 0;

pub fn pendingSignal() u8 {
    return @as(*volatile u8, &fatal_signal).*;
}

/// Every descriptor these calls open is closed on exec.
pub const Sys = struct {
    read: *const fn (Fd, []u8) Error!usize,
    write: *const fn (Fd, []const u8) Error!usize,
    open: *const fn ([:0]const u8, Open, u32) Error!Fd,
    close: *const fn (Fd) void,
    pipe: *const fn () Error![2]Fd,
    setNonblock: *const fn (Fd) void,
    rewind: *const fn (Fd) Error!void,
    truncate: *const fn (Fd) Error!void,
    fstat: *const fn (Fd) Error!Stat,
    lock: *const fn (Fd, bool) void,
    isatty: *const fn (Fd) bool,
    /// The terminal's device name.
    ttyName: *const fn (Fd, []u8) ?[]const u8,

    /// Returns once the program is running, or with the reason that it is not.
    spawn: *const fn (*const Spawn) Error!Pid,
    /// Replace this program. Returns only when that failed.
    exec: *const fn (*const Spawn) Error,
    exit: *const fn (u8) noreturn,
    /// End as the signal does by default.
    raise: *const fn (u8) noreturn,
    /// null: nothing has ended (only when not blocking). error.Intr: a fatal signal came.
    wait: *const fn (block: bool) Error!?Wait,
    /// Sleep until the descriptor (none when negative) has input, a child ends, a signal
    /// comes or the time (without limit when negative) is over. True: there is input.
    pause: *const fn (Fd, ms: i32) bool,
    kill: *const fn (Pid, u8) void,
    /// Catch the signals that end programs, and SIGCHLD.
    catchSignals: *const fn () void,
    signalName: *const fn (u8) []const u8,
    getpid: *const fn () Pid,

    chdir: *const fn ([:0]const u8) Error!void,
    getcwd: *const fn ([]u8) Error![]const u8,
    stat: *const fn ([:0]const u8, follow: bool) Error!Stat,
    readlink: *const fn ([:0]const u8, []u8) Error![]const u8,
    /// Calls `each` with every name in the directory.
    listDir: *const fn ([:0]const u8, *anyopaque, *const fn (*anyopaque, []const u8) void) Error!void,
    unlink: *const fn ([:0]const u8) Error!void,
    mkfifo: *const fn ([:0]const u8) Error!void,
    /// Set the modification time to now.
    touch: *const fn ([:0]const u8) Error!void,
    /// The user's home directory from the account database; "" is this user.
    homeOf: *const fn ([]const u8, []u8) ?[]const u8,

    /// Nanoseconds since 1970.
    now: *const fn () i64,
    loadAverage: *const fn () ?f64,
    random: *const fn () u64,
    host: []const u8,
    sig_term: u8,
};
