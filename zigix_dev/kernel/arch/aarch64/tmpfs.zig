/// tmpfs — writable in-memory filesystem for /tmp (aarch64 port).
///
/// Ported from the x86_64 tree (kernel/fs/tmpfs.zig) with tree-local imports.
/// Fixed pool of 4096 inodes. File data uses a direct table (256 pages, 1 MiB)
/// plus up to 8 on-demand single-indirect pages (512 page slots each), for a
/// per-file cap of 4352 pages = 17 MiB. Zig cc temp objects exceed 1 MiB, so
/// a 256-page cap breaks self-host builds (EFBIG mid-compile).
/// Inode numbers start at 0x20000 (pipes: 0x10000, procfs: 0x30000,
/// devfs: 0x40000, ext2 disk inodes: < 32768).

const pmm = @import("pmm.zig");
const vfs = @import("vfs.zig");
const uart = @import("uart.zig");

const types = struct {
    pub const PhysAddr = u64;
    pub const PAGE_SIZE: usize = 4096;
};

/// The allocator's addresses are already the kernel's: nothing to add.
const hhdm = struct {
    pub fn physToVirt(phys: u64) u64 {
        return phys;
    }
};

const MAX_NODES: usize = 4096; // zig cc creates many temp files/dirs during compilation
// ?PhysAddr = optional u64 = 16 bytes. One 4K page = 256 entries.
const DATA_PAGES_PER_BLOCK: usize = types.PAGE_SIZE / @sizeOf(?types.PhysAddr); // 256
const MAX_DIRECT_PAGES: usize = DATA_PAGES_PER_BLOCK; // 256 pages = 1 MiB direct
/// Single-indirect blocks: each is a PMM page holding raw PhysAddr entries
/// (8 bytes, 0 = hole) → 512 page slots per indirect block.
const INDIRECT_BLOCKS: usize = 8;
const PAGES_PER_INDIRECT: usize = types.PAGE_SIZE / @sizeOf(types.PhysAddr); // 512
/// Per-file cap: 256 + 8×512 = 4352 pages = 17 MiB.
pub const MAX_DATA_PAGES: usize = MAX_DIRECT_PAGES + INDIRECT_BLOCKS * PAGES_PER_INDIRECT;
const MAX_CHILDREN: usize = 128; // max children per dir, dynamically allocated
const CHILDREN_PER_BLOCK: usize = types.PAGE_SIZE / @sizeOf(usize); // 512 (pointer size)
const INO_BASE: u64 = 0x20000;

// --- Extended attributes ---
pub const MAX_XATTRS: usize = 8;
pub const MAX_XATTR_NAME: usize = 64;
pub const MAX_XATTR_VAL: usize = 256;

pub const Xattr = struct {
    in_use: bool = false,
    name: [MAX_XATTR_NAME]u8 = @as([MAX_XATTR_NAME]u8, @splat(0)),
    name_len: u8 = 0,
    value: [MAX_XATTR_VAL]u8 = @as([MAX_XATTR_VAL]u8, @splat(0)),
    value_len: u16 = 0,
};

// --- Hard link table ---
// Tmpfs nodes embed their name, so a node can't appear under two different names
// via the children array alone. The hard link table stores additional directory
// entries (name → node) for hard-linked files.
const MAX_HARD_LINKS: usize = 32;
const HardLinkEntry = struct {
    in_use: bool = false,
    parent: ?*TmpfsNode = null,
    target: ?*TmpfsNode = null,
    name: [256]u8 = @as([256]u8, @splat(0)),
    name_len: u8 = 0,
};
var hard_links: [MAX_HARD_LINKS]HardLinkEntry = @as([MAX_HARD_LINKS]HardLinkEntry, @splat(.{}));

pub const TmpfsNode = struct {
    name: [256]u8,
    name_len: u8,
    inode: vfs.Inode,
    /// Pointer to PMM-allocated page holding direct data page addresses.
    /// Each entry is ?PhysAddr (16 bytes). One 4K page = 256 entries.
    /// Null until first write (allocated on demand).
    data_pages_ptr: ?[*]?types.PhysAddr = null,
    data_pages_phys: types.PhysAddr = 0, // physical page for freeing
    /// Single-indirect blocks (allocated from PMM on demand, 0 = absent).
    /// Each holds PAGES_PER_INDIRECT raw PhysAddr slots (0 = hole).
    indirect_phys: [INDIRECT_BLOCKS]types.PhysAddr = @as([INDIRECT_BLOCKS]types.PhysAddr, @splat(0)),
    size: u64,
    /// Pointer to PMM-allocated page holding child pointers.
    /// Each entry is ?*TmpfsNode (8 bytes). One 4K page = 512 entries.
    /// Null until first child added (allocated on demand).
    children_ptr: ?[*]?*TmpfsNode = null,
    children_phys: types.PhysAddr = 0,
    child_count: u16,
    parent: ?*TmpfsNode,
    in_use: bool,
    xattrs: [MAX_XATTRS]Xattr = @as([MAX_XATTRS]Xattr, @splat(.{})),

    pub fn dataPages(self: *TmpfsNode) ?[*]?types.PhysAddr {
        return self.data_pages_ptr;
    }

    /// Return the physical data page backing file page `page_idx`, or null
    /// if the page is a hole (or beyond the per-file cap).
    pub fn getDataPage(self: *TmpfsNode, page_idx: usize) ?types.PhysAddr {
        if (page_idx < MAX_DIRECT_PAGES) {
            const dp = self.data_pages_ptr orelse return null;
            return dp[page_idx];
        }
        if (page_idx >= MAX_DATA_PAGES) return null;
        const rel = page_idx - MAX_DIRECT_PAGES;
        const ind_phys = self.indirect_phys[rel / PAGES_PER_INDIRECT];
        if (ind_phys == 0) return null;
        const tbl: [*]const types.PhysAddr = @ptrFromInt(hhdm.physToVirt(ind_phys));
        const entry = tbl[rel % PAGES_PER_INDIRECT];
        return if (entry == 0) null else entry;
    }

    /// Record `phys` as the backing page for file page `page_idx`, allocating
    /// the direct table / indirect block on demand. Returns false on OOM or
    /// beyond-cap index (caller must free `phys` in that case).
    fn setDataPage(self: *TmpfsNode, page_idx: usize, phys: types.PhysAddr) bool {
        if (page_idx < MAX_DIRECT_PAGES) {
            const dp = self.ensureDataPages() orelse return false;
            dp[page_idx] = phys;
            return true;
        }
        if (page_idx >= MAX_DATA_PAGES) return false;
        const rel = page_idx - MAX_DIRECT_PAGES;
        const slot = rel / PAGES_PER_INDIRECT;
        if (self.indirect_phys[slot] == 0) {
            const ind = pmm.allocPage() orelse return false;
            zeroPage(ind);
            self.indirect_phys[slot] = ind;
        }
        const tbl: [*]types.PhysAddr = @ptrFromInt(hhdm.physToVirt(self.indirect_phys[slot]));
        tbl[rel % PAGES_PER_INDIRECT] = phys;
        return true;
    }

    /// Free the backing page for file page `page_idx` (if any) and clear
    /// its slot. Used by setsize when shrinking.
    fn clearDataPage(self: *TmpfsNode, page_idx: usize) void {
        if (page_idx < MAX_DIRECT_PAGES) {
            const dp = self.data_pages_ptr orelse return;
            if (dp[page_idx]) |phys| {
                pmm.freePage(phys);
                dp[page_idx] = null;
            }
            return;
        }
        if (page_idx >= MAX_DATA_PAGES) return;
        const rel = page_idx - MAX_DIRECT_PAGES;
        const ind_phys = self.indirect_phys[rel / PAGES_PER_INDIRECT];
        if (ind_phys == 0) return;
        const tbl: [*]types.PhysAddr = @ptrFromInt(hhdm.physToVirt(ind_phys));
        const off = rel % PAGES_PER_INDIRECT;
        if (tbl[off] != 0) {
            pmm.freePage(tbl[off]);
            tbl[off] = 0;
        }
    }

    fn ensureDataPages(self: *TmpfsNode) ?[*]?types.PhysAddr {
        if (self.data_pages_ptr) |p| return p;
        const phys = pmm.allocPage() orelse return null;
        const virt = hhdm.physToVirt(phys);
        const ptr: [*]?types.PhysAddr = @ptrFromInt(virt);
        for (0..DATA_PAGES_PER_BLOCK) |i| ptr[i] = null;
        self.data_pages_ptr = ptr;
        self.data_pages_phys = phys;
        return ptr;
    }

    fn ensureChildren(self: *TmpfsNode) ?[*]?*TmpfsNode {
        if (self.children_ptr) |p| return p;
        const phys = pmm.allocPage() orelse return null;
        const virt = hhdm.physToVirt(phys);
        const ptr: [*]?*TmpfsNode = @ptrFromInt(virt);
        for (0..CHILDREN_PER_BLOCK) |i| ptr[i] = null;
        self.children_ptr = ptr;
        self.children_phys = phys;
        return ptr;
    }
};

var nodes: [MAX_NODES]TmpfsNode = undefined;
var next_ino: u64 = INO_BASE;
var initialized: bool = false;

const tmpfs_file_ops = vfs.FileOperations{
    .read = tmpfsRead,
    .write = tmpfsWrite,
    .truncate = tmpfsTruncate,
    .setsize = tmpfsSetsize,
};

const tmpfs_symlink_ops = vfs.FileOperations{
    .readlink = tmpfsReadlink,
};

const tmpfs_dir_ops = vfs.FileOperations{
    .readdir = tmpfsReaddir,
    .lookup = lookup,
    .create = create,
    .unlink = unlink,
    .rmdir = tmpfsRmdir,
    .rename = tmpfsRename,
    .link = tmpfsLink,
    .symlink = tmpfsSymlink,
};

/// Initialize tmpfs — create root directory, return its inode.
pub fn init() *vfs.Inode {
    for (0..MAX_NODES) |i| {
        nodes[i].in_use = false;
        nodes[i].child_count = 0;
        nodes[i].size = 0;
        nodes[i].parent = null;
        nodes[i].data_pages_ptr = null;
        nodes[i].data_pages_phys = 0;
        nodes[i].indirect_phys = @as([INDIRECT_BLOCKS]types.PhysAddr, @splat(0));
        nodes[i].children_ptr = null;
        nodes[i].children_phys = 0;
        nodes[i].xattrs = @as([MAX_XATTRS]Xattr, @splat(.{}));
    }
    initialized = true;

    const root = allocNode() orelse @panic("tmpfs: cannot alloc root");
    root.name[0] = '/';
    root.name_len = 1;
    root.inode = .{
        .ino = next_ino,
        .mode = vfs.S_IFDIR | 0o777,
        .size = 0,
        .nlink = 2,
        .ops = &tmpfs_dir_ops,
        .fs_data = @ptrCast(root),
    };
    next_ino += 1;
    root.parent = root;

    return &root.inode;
}

/// Create a file or directory in a parent directory.
fn create(parent: *vfs.Inode, name: []const u8, mode: u32) ?*vfs.Inode {
    if (parent.mode & vfs.S_IFMT != vfs.S_IFDIR) return null;
    const parent_node: *TmpfsNode = @alignCast(@ptrCast(parent.fs_data orelse return null));

    // Check for duplicate name
    if (parent_node.children_ptr) |cp| {
        for (0..parent_node.child_count) |i| {
            if (cp[i]) |child| {
                if (nameEq(child.name[0..child.name_len], name)) return null;
            }
        }
    }

    if (parent_node.child_count >= MAX_CHILDREN) return null;

    const node = allocNode() orelse return null;
    const len = if (name.len > 255) 255 else name.len;
    for (0..len) |i| {
        node.name[i] = name[i];
    }
    node.name_len = @truncate(len);
    node.parent = parent_node;

    const is_dir = (mode & vfs.S_IFMT == vfs.S_IFDIR);
    node.inode = .{
        .ino = next_ino,
        .mode = mode,
        .size = 0,
        .nlink = if (is_dir) 2 else 1,
        .ops = if (is_dir) &tmpfs_dir_ops else &tmpfs_file_ops,
        .fs_data = @ptrCast(node),
    };
    next_ino += 1;

    const cp = parent_node.ensureChildren() orelse {
        node.in_use = false;
        return null;
    };
    cp[parent_node.child_count] = node;
    parent_node.child_count += 1;

    return &node.inode;
}

/// Remove a file (not directory) from parent.
fn unlink(parent: *vfs.Inode, name: []const u8) bool {
    const parent_node: *TmpfsNode = @alignCast(@ptrCast(parent.fs_data orelse {
        uart.writeString("[tmpfs-unlink] no fs_data\n");
        return false;
    }));

    // Check regular children first
    const cp = parent_node.children_ptr orelse {
        // No children allocated — check hard links only (fall through below)
        for (0..MAX_HARD_LINKS) |i| {
            if (hard_links[i].in_use and hard_links[i].parent == parent_node) {
                if (nameEq(hard_links[i].name[0..hard_links[i].name_len], name)) {
                    const target = hard_links[i].target.?;
                    hard_links[i].in_use = false;
                    if (target.inode.nlink > 0) target.inode.nlink -= 1;
                    if (target.inode.nlink == 0) {
                        freeDataPages(target);
                        target.in_use = false;
                    }
                    return true;
                }
            }
        }
        return false;
    };
    var idx: ?usize = null;
    for (0..parent_node.child_count) |i| {
        if (cp[i]) |child| {
            if (nameEq(child.name[0..child.name_len], name)) {
                if (child.inode.mode & vfs.S_IFMT == vfs.S_IFDIR) return false;
                idx = i;
                break;
            }
        }
    }

    if (idx) |i| {
        const child = cp[i].?;

        // Remove directory entry (shift children down)
        var j: usize = i;
        while (j + 1 < parent_node.child_count) : (j += 1) {
            cp[j] = cp[j + 1];
        }
        cp[parent_node.child_count - 1] = null;
        parent_node.child_count -= 1;

        // Decrement nlink — only free node data when last link removed.
        if (child.inode.nlink > 0) child.inode.nlink -= 1;
        if (child.inode.nlink == 0) {
            freeDataPages(child);
            child.in_use = false;
        }

        return true;
    }

    // Check hard link table
    for (0..MAX_HARD_LINKS) |i| {
        if (hard_links[i].in_use and hard_links[i].parent == parent_node) {
            if (nameEq(hard_links[i].name[0..hard_links[i].name_len], name)) {
                const target = hard_links[i].target.?;
                hard_links[i].in_use = false;
                if (target.inode.nlink > 0) target.inode.nlink -= 1;
                if (target.inode.nlink == 0) {
                    freeDataPages(target);
                    target.in_use = false;
                }
                return true;
            }
        }
    }

    return false;
}

/// Remove an empty directory from parent.
fn tmpfsRmdir(parent: *vfs.Inode, name: []const u8) bool {
    const parent_node: *TmpfsNode = @alignCast(@ptrCast(parent.fs_data orelse return false));

    const cp = parent_node.children_ptr orelse return false;
    var idx: ?usize = null;
    for (0..parent_node.child_count) |i| {
        if (cp[i]) |child| {
            if (nameEq(child.name[0..child.name_len], name)) {
                if (child.inode.mode & vfs.S_IFMT != vfs.S_IFDIR) return false;
                if (child.child_count != 0) return false; // Not empty
                idx = i;
                break;
            }
        }
    }

    const i = idx orelse return false;
    const child = cp[i].?;

    freeDataPages(child);
    freeChildren(child);
    child.in_use = false;

    var j: usize = i;
    while (j + 1 < parent_node.child_count) : (j += 1) {
        cp[j] = cp[j + 1];
    }
    cp[parent_node.child_count - 1] = null;
    parent_node.child_count -= 1;

    return true;
}

/// Lookup a child by name in a directory.
fn lookup(parent: *vfs.Inode, name: []const u8) ?*vfs.Inode {
    const node: *TmpfsNode = @alignCast(@ptrCast(parent.fs_data orelse return null));

    if (node.children_ptr) |cp| {
        for (0..node.child_count) |i| {
            if (cp[i]) |child| {
                if (nameEq(child.name[0..child.name_len], name)) {
                    return &child.inode;
                }
            }
        }
    }
    // Check hard link table for additional names
    for (0..MAX_HARD_LINKS) |i| {
        if (hard_links[i].in_use and hard_links[i].parent == node) {
            if (nameEq(hard_links[i].name[0..hard_links[i].name_len], name)) {
                return &hard_links[i].target.?.inode;
            }
        }
    }
    return null;
}

// --- VFS operation implementations ---

fn tmpfsRead(desc: *vfs.FileDescription, buf: [*]u8, count: usize) isize {
    const node: *TmpfsNode = @alignCast(@ptrCast(desc.inode.fs_data orelse return 0));

    if (desc.offset >= node.size) return 0;

    const available: usize = @truncate(node.size - desc.offset);
    const to_read = @min(count, available);
    var read_total: usize = 0;
    var file_off = desc.offset;

    while (read_total < to_read) {
        const page_idx = file_off / types.PAGE_SIZE;
        const page_off: usize = @truncate(file_off % types.PAGE_SIZE);
        const chunk = @min(to_read - read_total, types.PAGE_SIZE - page_off);

        if (page_idx >= MAX_DATA_PAGES) break;

        const dp_phys = node.getDataPage(@as(usize, @truncate(page_idx)));
        if (dp_phys) |phys| {
            const ptr: [*]const u8 = @ptrFromInt(hhdm.physToVirt(phys));
            for (0..chunk) |i| {
                buf[read_total + i] = ptr[page_off + i];
            }
        } else {
            for (0..chunk) |i| {
                buf[read_total + i] = 0;
            }
        }

        read_total += chunk;
        file_off += chunk;
    }

    desc.offset = file_off;
    return @intCast(read_total);
}

fn tmpfsWrite(desc: *vfs.FileDescription, buf: [*]const u8, count: usize) isize {
    const node: *TmpfsNode = @alignCast(@ptrCast(desc.inode.fs_data orelse return -1));

    var file_off = desc.offset;
    if (desc.flags & vfs.O_APPEND != 0) {
        file_off = node.size;
    }

    var written: usize = 0;
    while (written < count) {
        const page_idx = file_off / types.PAGE_SIZE;
        const page_off: usize = @truncate(file_off % types.PAGE_SIZE);
        const chunk = @min(count - written, types.PAGE_SIZE - page_off);

        if (page_idx >= MAX_DATA_PAGES) {
            // Return -EFBIG (file too large) instead of silently writing 0.
            // Silent 0-byte return causes callers to retry forever (Toyota pattern
            // from Chaos Rocket: silent failure propagates instead of being detected).
            if (written == 0) return -@as(isize, 27); // EFBIG = 27
            break;
        }

        const idx: usize = @truncate(page_idx);
        const phys = node.getDataPage(idx) orelse blk: {
            const page = pmm.allocPage() orelse break;
            zeroPage(page);
            if (!node.setDataPage(idx, page)) {
                pmm.freePage(page);
                break;
            }
            break :blk page;
        };
        const ptr: [*]u8 = @ptrFromInt(hhdm.physToVirt(phys));
        for (0..chunk) |i| {
            ptr[page_off + i] = buf[written + i];
        }

        written += chunk;
        file_off += chunk;
    }

    if (file_off > node.size) {
        node.size = file_off;
        desc.inode.size = file_off;
    }
    desc.offset = file_off;

    return @intCast(written);
}

fn tmpfsTruncate(inode: *vfs.Inode) bool {
    const node: *TmpfsNode = @alignCast(@ptrCast(inode.fs_data orelse return false));
    freeDataPages(node);
    node.size = 0;
    inode.size = 0;
    return true;
}

/// ftruncate/fallocate to a specific (possibly non-zero) size.
/// Growing leaves holes (read as zeros, pages allocated on demand).
/// Shrinking frees pages beyond the new size and zeroes the partial tail
/// so a later re-extend doesn't expose stale data.
fn tmpfsSetsize(inode: *vfs.Inode, new_size: u64) bool {
    const node: *TmpfsNode = @alignCast(@ptrCast(inode.fs_data orelse return false));
    if (new_size > @as(u64, MAX_DATA_PAGES) * types.PAGE_SIZE) return false;

    if (new_size < node.size) {
        const first_dead: usize = @truncate((new_size + types.PAGE_SIZE - 1) / types.PAGE_SIZE);
        const old_last: usize = @truncate((node.size + types.PAGE_SIZE - 1) / types.PAGE_SIZE);
        var p = first_dead;
        while (p < old_last and p < MAX_DATA_PAGES) : (p += 1) {
            node.clearDataPage(p);
        }
        // Zero the tail of the boundary page
        const tail_off: usize = @truncate(new_size % types.PAGE_SIZE);
        if (tail_off != 0) {
            if (node.getDataPage(@as(usize, @truncate(new_size / types.PAGE_SIZE)))) |phys| {
                const ptr: [*]u8 = @ptrFromInt(hhdm.physToVirt(phys));
                for (tail_off..types.PAGE_SIZE) |i| ptr[i] = 0;
            }
        }
    }

    node.size = new_size;
    inode.size = new_size;
    return true;
}

fn tmpfsReaddir(desc: *vfs.FileDescription, entry: *vfs.DirEntry) bool {
    const node: *TmpfsNode = @alignCast(@ptrCast(desc.inode.fs_data orelse return false));

    // Positions 0 and 1 are "." and ".."; the entries follow.
    if (desc.offset < 2) {
        entry.name = @as([256]u8, @splat(0));
        entry.name[0] = '.';
        entry.name_len = 1;
        entry.ino = desc.inode.ino;
        if (desc.offset == 1) {
            entry.name[1] = '.';
            entry.name_len = 2;
            if (node.parent) |up| entry.ino = up.inode.ino;
        }
        entry.d_type = vfs.DT_DIR;
        desc.offset += 1;
        return true;
    }
    const idx: usize = @truncate(desc.offset - 2);

    // Regular children first
    if (idx < node.child_count) {
        const cp = node.children_ptr orelse return false;
        const child = cp[idx] orelse return false;
        entry.name = @as([256]u8, @splat(0));
        for (0..child.name_len) |i| entry.name[i] = child.name[i];
        entry.name_len = child.name_len;
        entry.ino = child.inode.ino;
        entry.d_type = switch (child.inode.mode & vfs.S_IFMT) {
            vfs.S_IFDIR => vfs.DT_DIR,
            vfs.S_IFLNK => vfs.DT_LNK,
            else => vfs.DT_REG,
        };
        desc.offset += 1;
        return true;
    }

    // Then hard link entries for this directory
    var hl_idx: usize = idx - node.child_count;
    for (0..MAX_HARD_LINKS) |i| {
        if (hard_links[i].in_use and hard_links[i].parent == node) {
            if (hl_idx == 0) {
                const target = hard_links[i].target.?;
                entry.name = @as([256]u8, @splat(0));
                for (0..hard_links[i].name_len) |j| entry.name[j] = hard_links[i].name[j];
                entry.name_len = hard_links[i].name_len;
                entry.ino = target.inode.ino;
                entry.d_type = if (target.inode.mode & vfs.S_IFMT == vfs.S_IFDIR) vfs.DT_DIR else vfs.DT_REG;
                desc.offset += 1;
                return true;
            }
            hl_idx -= 1;
        }
    }

    return false;
}

fn tmpfsReadlink(inode: *vfs.Inode, buf: [*]u8, bufsize: usize) isize {
    const node: *TmpfsNode = @alignCast(@ptrCast(inode.fs_data orelse return -1));
    const target_len = inode.size;
    if (target_len == 0) return 0;
    const page_phys = node.getDataPage(0) orelse return -1;
    const src: [*]const u8 = @ptrFromInt(hhdm.physToVirt(page_phys));
    const copy_len = if (target_len < bufsize) target_len else bufsize;
    for (0..copy_len) |i| buf[i] = src[i];
    return @intCast(copy_len);
}

/// Hard link: add a new directory entry pointing to an existing inode.
/// Uses the hard link table to store additional (name → node) mappings,
/// since tmpfs nodes embed their name and can't appear under two names
/// via the children array.
fn tmpfsLink(parent: *vfs.Inode, name: []const u8, target: *vfs.Inode) bool {
    const parent_node: *TmpfsNode = @alignCast(@ptrCast(parent.fs_data orelse return false));
    const target_node: *TmpfsNode = @alignCast(@ptrCast(target.fs_data orelse return false));

    // Check for duplicate name in children
    if (parent_node.children_ptr) |cp| {
        for (0..parent_node.child_count) |i| {
            if (cp[i]) |child| {
                if (nameEq(child.name[0..child.name_len], name)) return false;
            }
        }
    }
    // Check for duplicate name in hard link table
    for (0..MAX_HARD_LINKS) |i| {
        if (hard_links[i].in_use and hard_links[i].parent == parent_node) {
            if (nameEq(hard_links[i].name[0..hard_links[i].name_len], name)) return false;
        }
    }

    // Find a free hard link table entry
    for (0..MAX_HARD_LINKS) |i| {
        if (!hard_links[i].in_use) {
            hard_links[i].in_use = true;
            hard_links[i].parent = parent_node;
            hard_links[i].target = target_node;
            const len: u8 = if (name.len > 255) 255 else @truncate(name.len);
            for (0..len) |j| hard_links[i].name[j] = name[j];
            hard_links[i].name_len = len;
            target.nlink += 1;
            return true;
        }
    }
    return false; // Hard link table full
}

/// Symlink: create a new node storing the target path as data.
fn tmpfsSymlink(parent: *vfs.Inode, name: []const u8, target: []const u8) ?*vfs.Inode {
    const parent_node: *TmpfsNode = @alignCast(@ptrCast(parent.fs_data orelse return null));
    if (parent_node.child_count >= MAX_CHILDREN) return null;

    const node = allocNode() orelse return null;
    const len = if (name.len > 255) 255 else name.len;
    for (0..len) |i| node.name[i] = name[i];
    node.name_len = @truncate(len);
    node.parent = parent_node;

    node.inode = .{
        .ino = next_ino,
        .mode = vfs.S_IFLNK | 0o777,
        .size = target.len,
        .nlink = 1,
        .ops = &tmpfs_symlink_ops,
        .fs_data = @ptrCast(node),
    };
    next_ino += 1;

    // Store symlink target in first data page
    if (target.len > 0 and target.len <= types.PAGE_SIZE) {
        const page = pmm.allocPage() orelse {
            node.in_use = false;
            return null;
        };
        zeroPage(page);
        const ptr: [*]u8 = @ptrFromInt(hhdm.physToVirt(page));
        for (0..target.len) |i| ptr[i] = target[i];
        if (!node.setDataPage(0, page)) {
            pmm.freePage(page);
            node.in_use = false;
            return null;
        }
    }

    const cp = parent_node.ensureChildren() orelse {
        node.in_use = false;
        return null;
    };
    cp[parent_node.child_count] = node;
    parent_node.child_count += 1;

    return &node.inode;
}

fn tmpfsRename(old_parent: *vfs.Inode, old_name: []const u8, new_parent: *vfs.Inode, new_name: []const u8) bool {
    const old_node: *TmpfsNode = @alignCast(@ptrCast(old_parent.fs_data orelse return false));
    const new_node: *TmpfsNode = @alignCast(@ptrCast(new_parent.fs_data orelse return false));

    // Find the child in old parent
    const old_cp = old_node.children_ptr orelse return false;
    var child_ptr: ?*TmpfsNode = null;
    var old_idx: usize = 0;
    for (0..old_node.child_count) |i| {
        if (old_cp[i]) |child| {
            if (child.name_len == old_name.len) {
                var match = true;
                for (0..old_name.len) |j| {
                    if (child.name[j] != old_name[j]) {
                        match = false;
                        break;
                    }
                }
                if (match) {
                    child_ptr = child;
                    old_idx = i;
                    break;
                }
            }
        }
    }
    const child = child_ptr orelse return false;

    // Remove from old parent (shift children down)
    var i: usize = old_idx;
    while (i + 1 < old_node.child_count) : (i += 1) {
        old_cp[i] = old_cp[i + 1];
    }
    old_cp[old_node.child_count - 1] = null;
    old_node.child_count -= 1;

    // Update child name
    for (0..new_name.len) |j| child.name[j] = new_name[j];
    child.name_len = @truncate(new_name.len);
    child.parent = new_node;

    // Add to new parent
    if (new_node.child_count >= MAX_CHILDREN) return false;
    const new_cp = new_node.ensureChildren() orelse return false;
    new_cp[new_node.child_count] = child;
    new_node.child_count += 1;

    return true;
}

// --- Helpers ---

fn allocNode() ?*TmpfsNode {
    for (0..MAX_NODES) |i| {
        if (!nodes[i].in_use) {
            nodes[i].in_use = true;
            nodes[i].child_count = 0;
            nodes[i].size = 0;
            nodes[i].parent = null;
            nodes[i].data_pages_ptr = null;
            nodes[i].data_pages_phys = 0;
            nodes[i].indirect_phys = @as([INDIRECT_BLOCKS]types.PhysAddr, @splat(0));
            nodes[i].children_ptr = null;
            nodes[i].children_phys = 0;
            nodes[i].xattrs = @as([MAX_XATTRS]Xattr, @splat(.{}));
            return &nodes[i];
        }
    }
    return null;
}

fn freeDataPages(node: *TmpfsNode) void {
    // Direct pages + the direct table page itself.
    if (node.dataPages()) |dp| {
        for (0..MAX_DIRECT_PAGES) |i| {
            if (dp[i]) |phys| {
                pmm.freePage(phys);
                dp[i] = null;
            }
        }
    }
    if (node.data_pages_phys != 0) {
        pmm.freePage(node.data_pages_phys);
        node.data_pages_ptr = null;
        node.data_pages_phys = 0;
    }
    // Indirect data pages + the indirect table pages themselves.
    for (0..INDIRECT_BLOCKS) |s| {
        const ind_phys = node.indirect_phys[s];
        if (ind_phys == 0) continue;
        const tbl: [*]types.PhysAddr = @ptrFromInt(hhdm.physToVirt(ind_phys));
        for (0..PAGES_PER_INDIRECT) |i| {
            if (tbl[i] != 0) {
                pmm.freePage(tbl[i]);
                tbl[i] = 0;
            }
        }
        pmm.freePage(ind_phys);
        node.indirect_phys[s] = 0;
    }
}

fn freeChildren(node: *TmpfsNode) void {
    if (node.children_phys != 0) {
        pmm.freePage(node.children_phys);
        node.children_ptr = null;
        node.children_phys = 0;
    }
}

fn nameEq(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (0..a.len) |i| {
        if (a[i] != b[i]) return false;
    }
    return true;
}

/// Get a TmpfsNode from an inode, if (and only if) the inode belongs to
/// tmpfs. Verified by pointer-range check: fs_data must point into the
/// static node pool — robust regardless of ino values, unlike ino-range
/// heuristics.
pub fn nodeFromInode(inode: *vfs.Inode) ?*TmpfsNode {
    if (!initialized) return null;
    const p = @intFromPtr(inode.fs_data orelse return null);
    const base = @intFromPtr(&nodes[0]);
    const end = base + @sizeOf(@TypeOf(nodes));
    if (p < base or p >= end) return null;
    return @alignCast(@ptrCast(inode.fs_data.?));
}

/// Zero the byte range [offset, offset+len) without changing file size
/// (fallocate PUNCH_HOLE|KEEP_SIZE). Never-allocated pages are already zero.
pub fn punchHole(node: *TmpfsNode, offset: u64, len: u64) void {
    const end = offset + len;
    var pos = offset;
    while (pos < end) {
        const page_idx = pos / types.PAGE_SIZE;
        const page_off: usize = @truncate(pos % types.PAGE_SIZE);
        const chunk = @min(end - pos, types.PAGE_SIZE - page_off);
        if (page_idx >= MAX_DATA_PAGES) break;
        if (node.getDataPage(@as(usize, @truncate(page_idx)))) |phys| {
            const base: [*]u8 = @ptrFromInt(hhdm.physToVirt(phys));
            for (0..@as(usize, @truncate(chunk))) |k| base[page_off + k] = 0;
        }
        pos += chunk;
    }
}

// --- Extended attribute operations (dispatched from the xattr syscalls) ---
// Each returns null when the inode is NOT a tmpfs inode (caller falls back
// to the ext2 implementation), otherwise a Linux-style result/errno.

const ENODATA: i64 = -61;
const ERANGE: i64 = -34;
const ENOSPC: i64 = -28;
const EEXIST: i64 = -17;

const XATTR_CREATE: u32 = 1;
const XATTR_REPLACE: u32 = 2;

fn findXattr(node: *TmpfsNode, name: []const u8) ?*Xattr {
    for (0..MAX_XATTRS) |i| {
        const x = &node.xattrs[i];
        if (x.in_use and nameEq(x.name[0..x.name_len], name)) return x;
    }
    return null;
}

/// getxattr: buf.len == 0 → size query. Returns value length or -errno.
pub fn xattrGet(inode: *vfs.Inode, name: []const u8, buf: []u8) ?i64 {
    const node = nodeFromInode(inode) orelse return null;
    const x = findXattr(node, name) orelse return ENODATA;
    const vlen: usize = x.value_len;
    if (buf.len == 0) return @intCast(vlen);
    if (buf.len < vlen) return ERANGE;
    for (0..vlen) |i| buf[i] = x.value[i];
    return @intCast(vlen);
}

/// setxattr. Returns 0 or -errno.
pub fn xattrSet(inode: *vfs.Inode, name: []const u8, value: []const u8, flags: u32) ?i64 {
    const node = nodeFromInode(inode) orelse return null;
    if (name.len == 0 or name.len > MAX_XATTR_NAME) return ERANGE;
    if (value.len > MAX_XATTR_VAL) return ERANGE;

    if (findXattr(node, name)) |x| {
        if (flags & XATTR_CREATE != 0) return EEXIST;
        x.value_len = @truncate(value.len);
        for (0..value.len) |i| x.value[i] = value[i];
        return 0;
    }
    if (flags & XATTR_REPLACE != 0) return ENODATA;

    for (0..MAX_XATTRS) |i| {
        const x = &node.xattrs[i];
        if (!x.in_use) {
            x.in_use = true;
            x.name = @as([MAX_XATTR_NAME]u8, @splat(0));
            for (0..name.len) |j| x.name[j] = name[j];
            x.name_len = @truncate(name.len);
            x.value_len = @truncate(value.len);
            for (0..value.len) |j| x.value[j] = value[j];
            return 0;
        }
    }
    return ENOSPC;
}

/// listxattr: buf.len == 0 → size query. Returns total list length or -errno.
pub fn xattrList(inode: *vfs.Inode, buf: []u8) ?i64 {
    const node = nodeFromInode(inode) orelse return null;
    var total: usize = 0;
    for (0..MAX_XATTRS) |i| {
        if (node.xattrs[i].in_use) total += @as(usize, node.xattrs[i].name_len) + 1;
    }
    if (buf.len == 0) return @intCast(total);
    if (buf.len < total) return ERANGE;
    var off: usize = 0;
    for (0..MAX_XATTRS) |i| {
        const x = &node.xattrs[i];
        if (!x.in_use) continue;
        for (0..x.name_len) |j| buf[off + j] = x.name[j];
        buf[off + x.name_len] = 0;
        off += @as(usize, x.name_len) + 1;
    }
    return @intCast(total);
}

/// removexattr. Returns 0 or -errno.
pub fn xattrRemove(inode: *vfs.Inode, name: []const u8) ?i64 {
    const node = nodeFromInode(inode) orelse return null;
    const x = findXattr(node, name) orelse return ENODATA;
    x.in_use = false;
    x.name_len = 0;
    x.value_len = 0;
    return 0;
}

fn zeroPage(phys: types.PhysAddr) void {
    const ptr: [*]u8 = @ptrFromInt(hhdm.physToVirt(phys));
    for (0..types.PAGE_SIZE) |i| {
        ptr[i] = 0;
    }
}
