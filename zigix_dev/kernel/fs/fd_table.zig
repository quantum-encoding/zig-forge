/// Per-process file descriptor table management and serial I/O backend.
///
/// fd 0, 1, 2 = the serial console, a terminal (drivers/tty.zig)
///
/// Serial FileDescriptions are static singletons shared across all processes.

const vfs = @import("vfs.zig");
const serial = @import("../arch/x86_64/serial.zig");
const console = @import("../drivers/console.zig");
const scheduler = @import("../proc/scheduler.zig");

pub const MAX_FDS: usize = 1024; // Zig compiler opens 100s of source files simultaneously

// --- Serial I/O backend ---

pub const serial_ops = vfs.FileOperations{
    .read = serialRead,
    .write = serialWrite,
    .close = null, // Never close serial fds
    .readdir = null,
};

var serial_inode = vfs.Inode{
    .ino = 0, // Special: device inode
    .mode = 0o020666, // Character device, rw-rw-rw-
    .size = 0,
    .nlink = 1,
    .ops = &serial_ops,
    .fs_data = null,
};

// Static FileDescriptions for stdin/stdout/stderr — never freed
var stdin_desc = vfs.FileDescription{
    .inode = &serial_inode,
    .offset = 0,
    .flags = vfs.O_RDONLY,
    .ref_count = 255, // Sentinel: never release
    .in_use = true,
};

var stdout_desc = vfs.FileDescription{
    .inode = &serial_inode,
    .offset = 0,
    .flags = vfs.O_WRONLY,
    .ref_count = 255,
    .in_use = true,
};

var stderr_desc = vfs.FileDescription{
    .inode = &serial_inode,
    .offset = 0,
    .flags = vfs.O_WRONLY,
    .ref_count = 255,
    .in_use = true,
};

/// Initialize a process's fd table with stdin/stdout/stderr.
pub fn initStdio(table: *[MAX_FDS]?*vfs.FileDescription) void {
    for (0..MAX_FDS) |i| {
        table[i] = null;
    }
    table[0] = &stdin_desc;
    table[1] = &stdout_desc;
    table[2] = &stderr_desc;
}

/// Allocate the lowest available fd for a FileDescription.
pub fn fdAlloc(table: *[MAX_FDS]?*vfs.FileDescription, desc: *vfs.FileDescription) ?u32 {
    for (0..MAX_FDS) |i| {
        if (table[i] == null) {
            table[i] = desc;
            return @truncate(i);
        }
    }
    return null;
}

/// Look up a FileDescription by fd number.
pub fn fdGet(table: *[MAX_FDS]?*vfs.FileDescription, fd: u64) ?*vfs.FileDescription {
    if (fd >= MAX_FDS) return null;
    return table[@as(usize, @truncate(fd))];
}

/// Close an fd: release the FileDescription, clear the slot.
pub fn fdClose(table: *[MAX_FDS]?*vfs.FileDescription, fd: u64) bool {
    if (fd >= MAX_FDS) return false;
    const idx: usize = @truncate(fd);
    const desc = table[idx] orelse return false;
    table[idx] = null;
    vfs.releaseFileDescription(desc);
    return true;
}

/// Duplicate oldfd onto newfd. Closes newfd if open. Returns 0 on success, -1 on error.
pub fn fdDup2(table: *[MAX_FDS]?*vfs.FileDescription, oldfd: u64, newfd: u64) i32 {
    if (oldfd >= MAX_FDS or newfd >= MAX_FDS) return -1;
    const old_idx: usize = @truncate(oldfd);
    const new_idx: usize = @truncate(newfd);
    const src = table[old_idx] orelse return -1;
    // Onto itself: nothing to do. Releasing first would free the one
    // description both numbers name.
    if (old_idx == new_idx) return 0;

    // Close newfd if currently open
    if (table[new_idx]) |existing| {
        vfs.releaseFileDescription(existing);
    }

    table[new_idx] = src;
    src.ref_count += 1;
    return 0;
}

// --- Serial operation implementations ---

// The console terminal (drivers/tty.zig) does the line discipline; read(2)
// and readv(2) on the console go to it directly so they can wait.

fn serialRead(_: *vfs.FileDescription, buf: [*]u8, count: usize) isize {
    return @import("../drivers/tty.zig").readNow(buf, count);
}

fn serialWrite(_: *vfs.FileDescription, buf: [*]const u8, count: usize) isize {
    return @import("../drivers/tty.zig").write(buf, count);
}
