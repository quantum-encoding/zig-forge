//! System error codes as a Zig error set, with the wording GNU tools print.

const std = @import("std");

/// One member per errno the utilities can meet. `EUNKNOWN` stands for any other.
pub const Error = error{
    EPERM,
    ENOENT,
    ESRCH,
    EINTR,
    EIO,
    ENXIO,
    E2BIG,
    ENOEXEC,
    EBADF,
    ECHILD,
    EAGAIN,
    ENOMEM,
    EACCES,
    EFAULT,
    ENOTBLK,
    EBUSY,
    EEXIST,
    EXDEV,
    ENODEV,
    ENOTDIR,
    EISDIR,
    EINVAL,
    ENFILE,
    EMFILE,
    ENOTTY,
    ETXTBSY,
    EFBIG,
    ENOSPC,
    ESPIPE,
    EROFS,
    EMLINK,
    EPIPE,
    EDOM,
    ERANGE,
    EDESTADDRREQ,
    EMSGSIZE,
    ENOPROTOOPT,
    EPROTO,
    EPROTONOSUPPORT,
    EAFNOSUPPORT,
    ENETDOWN,
    ENETRESET,
    ENOBUFS,
    EHOSTDOWN,
    ENONET,
    EDEADLK,
    ENAMETOOLONG,
    ENOLCK,
    ENOSYS,
    ENOTEMPTY,
    ELOOP,
    EOVERFLOW,
    ENOTSOCK,
    EOPNOTSUPP,
    EADDRINUSE,
    EADDRNOTAVAIL,
    ENETUNREACH,
    ECONNRESET,
    ENOTCONN,
    ETIMEDOUT,
    ECONNREFUSED,
    EHOSTUNREACH,
    EALREADY,
    EINPROGRESS,
    ESTALE,
    EDQUOT,
    ECANCELED,
    ENODATA,
    EUNKNOWN,
};

const Row = struct { []const u8, Error, []const u8 };
const table = [_]Row{
    .{ "PERM", error.EPERM, "Operation not permitted" },
    .{ "NOENT", error.ENOENT, "No such file or directory" },
    .{ "SRCH", error.ESRCH, "No such process" },
    .{ "INTR", error.EINTR, "Interrupted system call" },
    .{ "IO", error.EIO, "Input/output error" },
    .{ "NXIO", error.ENXIO, "No such device or address" },
    .{ "2BIG", error.E2BIG, "Argument list too long" },
    .{ "NOEXEC", error.ENOEXEC, "Exec format error" },
    .{ "BADF", error.EBADF, "Bad file descriptor" },
    .{ "CHILD", error.ECHILD, "No child processes" },
    .{ "AGAIN", error.EAGAIN, "Resource temporarily unavailable" },
    .{ "NOMEM", error.ENOMEM, "Cannot allocate memory" },
    .{ "ACCES", error.EACCES, "Permission denied" },
    .{ "FAULT", error.EFAULT, "Bad address" },
    .{ "NOTBLK", error.ENOTBLK, "Block device required" },
    .{ "BUSY", error.EBUSY, "Device or resource busy" },
    .{ "EXIST", error.EEXIST, "File exists" },
    .{ "XDEV", error.EXDEV, "Invalid cross-device link" },
    .{ "NODEV", error.ENODEV, "No such device" },
    .{ "NOTDIR", error.ENOTDIR, "Not a directory" },
    .{ "ISDIR", error.EISDIR, "Is a directory" },
    .{ "INVAL", error.EINVAL, "Invalid argument" },
    .{ "NFILE", error.ENFILE, "Too many open files in system" },
    .{ "MFILE", error.EMFILE, "Too many open files" },
    .{ "NOTTY", error.ENOTTY, "Inappropriate ioctl for device" },
    .{ "TXTBSY", error.ETXTBSY, "Text file busy" },
    .{ "FBIG", error.EFBIG, "File too large" },
    .{ "NOSPC", error.ENOSPC, "No space left on device" },
    .{ "SPIPE", error.ESPIPE, "Illegal seek" },
    .{ "ROFS", error.EROFS, "Read-only file system" },
    .{ "MLINK", error.EMLINK, "Too many links" },
    .{ "PIPE", error.EPIPE, "Broken pipe" },
    .{ "DOM", error.EDOM, "Numerical argument out of domain" },
    .{ "RANGE", error.ERANGE, "Numerical result out of range" },
    .{ "DEADLK", error.EDEADLK, "Resource deadlock avoided" },
    .{ "NAMETOOLONG", error.ENAMETOOLONG, "File name too long" },
    .{ "NOLCK", error.ENOLCK, "No locks available" },
    .{ "NOSYS", error.ENOSYS, "Function not implemented" },
    .{ "NOTEMPTY", error.ENOTEMPTY, "Directory not empty" },
    .{ "LOOP", error.ELOOP, "Too many levels of symbolic links" },
    .{ "OVERFLOW", error.EOVERFLOW, "Value too large for defined data type" },
    .{ "DESTADDRREQ", error.EDESTADDRREQ, "Destination address required" },
    .{ "MSGSIZE", error.EMSGSIZE, "Message too long" },
    .{ "NOPROTOOPT", error.ENOPROTOOPT, "Protocol not available" },
    .{ "PROTO", error.EPROTO, "Protocol error" },
    .{ "PROTONOSUPPORT", error.EPROTONOSUPPORT, "Protocol not supported" },
    .{ "AFNOSUPPORT", error.EAFNOSUPPORT, "Address family not supported by protocol" },
    .{ "NETDOWN", error.ENETDOWN, "Network is down" },
    .{ "NETRESET", error.ENETRESET, "Network dropped connection on reset" },
    .{ "NOBUFS", error.ENOBUFS, "No buffer space available" },
    .{ "HOSTDOWN", error.EHOSTDOWN, "Host is down" },
    .{ "NONET", error.ENONET, "Machine is not on the network" },
    .{ "NOTSOCK", error.ENOTSOCK, "Socket operation on non-socket" },
    .{ "OPNOTSUPP", error.EOPNOTSUPP, "Operation not supported" },
    .{ "ADDRINUSE", error.EADDRINUSE, "Address already in use" },
    .{ "ADDRNOTAVAIL", error.EADDRNOTAVAIL, "Cannot assign requested address" },
    .{ "NETUNREACH", error.ENETUNREACH, "Network is unreachable" },
    .{ "CONNRESET", error.ECONNRESET, "Connection reset by peer" },
    .{ "NOTCONN", error.ENOTCONN, "Transport endpoint is not connected" },
    .{ "TIMEDOUT", error.ETIMEDOUT, "Connection timed out" },
    .{ "CONNREFUSED", error.ECONNREFUSED, "Connection refused" },
    .{ "HOSTUNREACH", error.EHOSTUNREACH, "No route to host" },
    .{ "ALREADY", error.EALREADY, "Operation already in progress" },
    .{ "INPROGRESS", error.EINPROGRESS, "Operation now in progress" },
    .{ "STALE", error.ESTALE, "Stale file handle" },
    .{ "DQUOT", error.EDQUOT, "Disk quota exceeded" },
    .{ "CANCELED", error.ECANCELED, "Operation canceled" },
    .{ "NODATA", error.ENODATA, "No data available" },
    // What macOS says where Linux says the above.
    .{ "NOATTR", error.ENODATA, "No data available" },
};

/// Turn an errno value of the target system into an `Error`.
pub fn from(e: std.posix.E) Error {
    inline for (table) |r| {
        if (@hasField(std.posix.E, r[0]) and e == @field(std.posix.E, r[0])) return r[1];
    }
    return error.EUNKNOWN;
}

/// The message glibc's strerror gives for this error. Accepts any error value so
/// callers can pass on what `catch` gave them; foreign errors print their name.
pub fn message(e: anyerror) []const u8 {
    for (table) |r| {
        if (e == r[1]) return r[2];
    }
    if (e == error.OutOfMemory) return "Cannot allocate memory";
    if (e == error.EUNKNOWN) return "Unknown error";
    return @errorName(e);
}

test "round trip through the platform's errno" {
    try std.testing.expectEqual(error.ENOENT, from(.NOENT));
    try std.testing.expectEqual(error.ENOSPC, from(.NOSPC));
    try std.testing.expectEqualStrings("Directory not empty", message(error.ENOTEMPTY));
}
