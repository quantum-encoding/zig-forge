//! Duplicate file finder
//!
//! Algorithm:
//! 1. Walk directories → collect files with metadata
//! 2. Group by size (files with unique sizes can't be duplicates)
//! 3. Quick hash (first 4KB) for fast rejection - PARALLEL
//! 4. Full hash (BLAKE3) for confirmation - PARALLEL
//! 5. Group duplicates
//! 6. Optionally roll file identities up into directory identities (dirs.zig)
//!
//! Performance: Uses parallel hashing to saturate NVMe bandwidth.
//! NVMe drives perform best with high queue depth (32-64 concurrent I/O).

const std = @import("std");
const types = @import("types.zig");
const hasher = @import("hasher.zig");
const fast_walker = @import("fast_walker.zig");
const parallel = @import("parallel.zig");
const dirs = @import("dirs.zig");
const chunked = @import("chunked.zig");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const realpath = @import("realpath.zig");

/// Cross-platform timestamp for elapsed time measurement using clock_gettime
const Timestamp = struct {
    ts: sys.c.timespec,

    fn now() Timestamp {
        var ts: sys.c.timespec = undefined;
        _ = sys.c.clock_gettime(.MONOTONIC, &ts);
        return .{ .ts = ts };
    }

    fn elapsedNs(end: Timestamp, start: Timestamp) u64 {
        const end_ns: i128 = @as(i128, end.ts.sec) * 1_000_000_000 + end.ts.nsec;
        const start_ns: i128 = @as(i128, start.ts.sec) * 1_000_000_000 + start.ts.nsec;
        const diff = end_ns - start_ns;
        return if (diff > 0) @intCast(diff) else 0;
    }
};

/// Duplicate file finder
pub const DupeFinder = struct {
    allocator: std.mem.Allocator,
    config: types.Config,
    /// All files scanned
    files: std.ArrayListUnmanaged(types.FileEntry),
    /// Duplicate groups
    groups: std.ArrayListUnmanaged(types.DuplicateGroup),
    /// Progress callback
    progress_callback: ?types.ProgressCallback,
    /// Current progress
    progress: types.Progress,
    /// Summary statistics
    summary: types.DuplicateSummary,
    /// File hasher
    file_hasher: hasher.FileHasher,
    /// Paths that could not be walked (unreadable, missing, not a directory).
    /// Counted rather than printed: this type is linked into GUI apps over the
    /// C FFI, where a write to stderr is invisible at best.
    failed_paths: u64,
    /// Directory-level results; present only when `config.analyze_dirs`.
    dir_analysis: ?dirs.Analysis,
    /// Owns every path in `files` (taken over from the walker), so each path
    /// exists once. Empty until a scan has collected files.
    path_storage: fast_walker.StringStorage,
    /// Entries a directory-analysis walk left out, and why (taken over from
    /// the walker; paths live in `path_storage`). Empty otherwise.
    skips: std.ArrayListUnmanaged(fast_walker.SkipRecord),

    pub fn init(allocator: std.mem.Allocator, config: types.Config) DupeFinder {
        return .{
            .allocator = allocator,
            .config = config,
            .files = .empty,
            .groups = .empty,
            .progress_callback = null,
            .progress = .{
                .phase = .scanning,
                .files_processed = 0,
                .files_total = 0,
                .bytes_processed = 0,
                .bytes_total = 0,
                .current_file = null,
            },
            .summary = std.mem.zeroes(types.DuplicateSummary),
            .file_hasher = hasher.FileHasher.init(config.hash_algorithm),
            .failed_paths = 0,
            .dir_analysis = null,
            .path_storage = .{},
            .skips = .empty,
        };
    }

    pub fn deinit(self: *DupeFinder) void {
        // Paths are borrowed from `path_storage`; there is nothing per file to free.
        self.files.deinit(self.allocator);
        self.skips.deinit(self.allocator);
        self.path_storage.deinit(self.allocator);

        for (self.groups.items) |*g| {
            g.deinit();
        }
        self.groups.deinit(self.allocator);

        if (self.dir_analysis) |*analysis| analysis.deinit();
    }

    /// Set progress callback
    pub fn setProgressCallback(self: *DupeFinder, callback: types.ProgressCallback) void {
        self.progress_callback = callback;
    }

    /// Scan directories for duplicates
    pub fn scan(self: *DupeFinder, paths: []const []const u8) !void {
        const start_time = Timestamp.now();

        // Phase 1: Walk directories using fast_walker (statx optimization)
        self.updateProgress(.scanning, 0, 0, null);

        // One walker for every root: its inode table is what stops a file
        // reachable from two roots being reported as a duplicate of itself.
        var fw = fast_walker.FastWalker.init(self.allocator);
        defer fw.deinit();

        fw.setMonitor(self.config.monitor);
        fw.setIncludeHidden(self.config.include_hidden);
        fw.setExcludes(self.config.excludes);
        fw.setExcludeCacheDirs(self.config.exclude_cache_dirs);
        fw.setOneFilesystem(self.config.one_filesystem);
        fw.setSkipAppLibraries(self.config.skip_app_libraries);
        fw.enableHardLinkDetection();
        // Never download a cloud placeholder to look inside it (macOS): the
        // walk reports it as dataless and it is left out (see groupBySize).
        fw.setNoMaterialize(true);
        // The walk is syscall-bound, so it uses the same parallelism as hashing.
        fw.setThreads(self.config.getThreadCount());

        if (self.config.analyze_dirs) {
            // A directory verdict has to rest on everything the directory
            // holds, so the size window moves from the walk to the reported
            // groups (see buildDuplicateGroups). Symlinks are recorded, not
            // followed: followed, a link to a sibling makes that sibling look
            // like a second copy of itself.
            fw.enableTreeRecording();
            fw.setSizeFilter(0, 0);
            fw.setFollowSymlinks(false);
        } else {
            fw.setSizeFilter(self.config.min_size, self.config.max_size);
            fw.setFollowSymlinks(self.config.follow_symlinks);
        }

        // Walked by their real paths, so every rule that matches paths
        // (protection above all) sees where the files really are.
        const roots = try self.coveringRoots(paths);
        defer realpath.freeAll(self.allocator, roots);
        self.summary.overlapping_roots = paths.len - roots.len;
        const real_excludes = try realpath.allOrGiven(self.allocator, self.config.exclude_paths);
        defer realpath.freeAll(self.allocator, real_excludes);
        var exclude_paths: std.ArrayListUnmanaged([]const u8) = .empty;
        defer exclude_paths.deinit(self.allocator);
        for (real_excludes) |p| try exclude_paths.append(self.allocator, p);
        // From macOS `/`, the Data volume is walked through its firmlinks
        // only: walked under its mount point too, each of its files would be
        // listed twice and offered for deletion as a copy of itself.
        if (realpath.dataVolumeUnder(roots)) |data| {
            try fw.allowDevice(data.dev);
            try exclude_paths.append(self.allocator, data.path);
        }
        fw.setExcludePaths(exclude_paths.items);

        const failures = try self.allocator.alloc(?anyerror, roots.len);
        defer self.allocator.free(failures);
        @memset(failures, null);
        try fw.walkRoots(roots, failures);
        for (failures) |failure| {
            if (failure != null) self.failed_paths += 1;
        }

        // Hard links and cross-worker directory verdicts are settled here,
        // once, across every root.
        try fw.finish();

        // Convert to FileEntry, borrowing the walker's path strings, then take
        // over the storage that holds them. Indices are kept: `FileEntry.link_of`
        // refers to positions in the walker's list. The walker's directory and
        // link records point into the same storage and stay valid below.
        std.debug.assert(self.files.items.len == 0 and self.path_storage.arenas.items.len == 0);
        self.files.deinit(self.allocator);
        self.files = fw.takeFiles();
        self.path_storage = fw.takeStrings();
        self.skips = fw.skips;
        fw.skips = .empty;

        self.summary.excluded_entries = fw.stats.excluded;
        self.summary.bytes_scanned = fw.stats.total_size;

        // Extra hard links are carried for directory analysis only.
        self.summary.files_scanned = fw.stats.files_found;

        try markClonesHeldElsewhere(self.allocator, self.files.items);

        if (self.files.items.len == 0) {
            self.updateProgress(.done, 0, 0, null);
            return;
        }

        // Phase 2: Group by size
        self.updateProgress(.size_grouping, 0, self.files.items.len, null);
        var size_groups = try self.groupBySize();
        defer {
            var iter = size_groups.valueIterator();
            while (iter.next()) |g| g.deinit();
            size_groups.deinit();
        }

        self.summary.size_groups = size_groups.count();
        self.summary.candidate_files = self.countCandidates(&size_groups);

        // Phase 3: Quick hash candidates
        try self.quickHashGroups(&size_groups);

        try self.checkCancelled();

        // Phase 4: Full hash remaining candidates
        try self.fullHashGroups(&size_groups);
        // Hashes missing because the scan was stopped must not be read as
        // "these files are unique": never build results from a cancelled run.
        try self.checkCancelled();

        // Phase 5: Build duplicate groups
        self.updateProgress(.reporting, 0, 0, null);
        try self.buildDuplicateGroups(&size_groups);

        // Calculate summary
        const end_time = Timestamp.now();
        self.summary.scan_time_ns = end_time.elapsedNs(start_time);
        self.summary.duplicate_groups = self.groups.items.len;

        var total_dupes: u64 = 0;
        var total_savings: u64 = 0;
        for (self.groups.items) |*g| {
            total_dupes += g.count() - 1; // Exclude one "original"
            total_savings += g.savings;
        }
        self.summary.duplicate_files = total_dupes;
        self.summary.space_savings = total_savings;

        // Phase 6: Directory analysis (no I/O - reuses the hashes above)
        if (self.config.analyze_dirs) {
            self.dir_analysis = try dirs.analyze(
                self.allocator,
                self.files.items,
                fw.dirs.items,
                fw.links.items,
                self.config.hash_algorithm,
                .{ .skips = self.skips.items, .max_overlaps = self.config.max_overlaps },
            );
        }

        self.updateProgress(.done, self.files.items.len, self.files.items.len, null);
    }

    /// Get duplicate groups
    pub fn getGroups(self: *const DupeFinder) []types.DuplicateGroup {
        return self.groups.items;
    }

    /// Directory-level results, or null unless `config.analyze_dirs` was set.
    pub fn getDirAnalysis(self: *const DupeFinder) ?*const dirs.Analysis {
        return if (self.dir_analysis) |*analysis| analysis else null;
    }

    /// What a directory-analysis scan left out, and why; empty otherwise.
    pub fn getSkips(self: *const DupeFinder) []const fast_walker.SkipRecord {
        return self.skips.items;
    }

    /// Number of input paths that could not be walked at all.
    pub fn getFailedPathCount(self: *const DupeFinder) u64 {
        return self.failed_paths;
    }

    /// Get summary statistics
    pub fn getSummary(self: *const DupeFinder) *const types.DuplicateSummary {
        return &self.summary;
    }

    // ========================================================================
    // Private implementation
    // ========================================================================

    /// The subset of `paths` (order kept) left after dropping every root that
    /// another root already covers — the same directory given twice, or a
    /// directory inside another. Walking both would list each file under the
    /// inner root twice, and the two entries would then be reported as
    /// duplicates of each other: one file, offered for deletion as its own
    /// copy. Compared by canonical path, so a symlinked spelling of a root is
    /// caught too. Caller frees the slice (not the strings).
    fn coveringRoots(self: *DupeFinder, paths: []const []const u8) ![][]u8 {
        return coveringRootsOf(self.allocator, paths);
    }

    const SizeGroup = struct {
        size: u64,
        indices: std.ArrayListUnmanaged(usize),
        allocator: std.mem.Allocator,

        fn init(allocator: std.mem.Allocator, size: u64) SizeGroup {
            return .{
                .size = size,
                .indices = .empty,
                .allocator = allocator,
            };
        }

        fn deinit(self: *SizeGroup) void {
            self.indices.deinit(self.allocator);
        }
    };

    fn groupBySize(self: *DupeFinder) !std.AutoHashMap(u64, SizeGroup) {
        var groups = std.AutoHashMap(u64, SizeGroup).init(self.allocator);
        errdefer {
            var iter = groups.valueIterator();
            while (iter.next()) |g| g.deinit();
            groups.deinit();
        }

        // Every empty file holds the same (no) content, so none is read: a
        // duplicate scan does not report them, and folder analysis gets the
        // empty-content hash directly.
        const empty_hash = hasher.FileHasher.init(self.config.hash_algorithm).hashBytes(&.{});

        for (self.files.items, 0..) |*entry, idx| {
            // An extra hard link is the same file, not a copy of it.
            if (entry.link_of != null) continue;
            // A cloud placeholder's content is not on this disk; reading it
            // would download it. It is counted, not compared.
            if (entry.dataless) {
                self.summary.dataless_skipped += 1;
                self.summary.dataless_bytes +|= entry.size;
                continue;
            }
            if (entry.size == 0) {
                self.summary.empty_files += 1;
                if (self.config.analyze_dirs) entry.hash = empty_hash;
                continue;
            }

            const gop = try groups.getOrPut(entry.size);
            if (!gop.found_existing) {
                gop.value_ptr.* = SizeGroup.init(self.allocator, entry.size);
            }
            try gop.value_ptr.indices.append(self.allocator, idx);

            self.progress.files_processed = idx + 1;
            if (self.progress_callback) |cb| cb(&self.progress);
        }

        // Remove groups with only one file (can't be duplicates)
        var to_remove: std.ArrayListUnmanaged(u64) = .empty;
        defer to_remove.deinit(self.allocator);

        var iter = groups.iterator();
        while (iter.next()) |kv| {
            if (kv.value_ptr.indices.items.len < 2) {
                self.summary.unique_size_files += kv.value_ptr.indices.items.len;
                kv.value_ptr.deinit();
                try to_remove.append(self.allocator, kv.key_ptr.*);
            }
        }

        for (to_remove.items) |size| {
            _ = groups.remove(size);
        }

        try self.linkClones(&groups);
        return groups;
    }

    /// Within each size group, point every pure clone (same volume, same
    /// APFS data-stream id) at the first of its kind: they share their
    /// blocks, so their content is read once and their hashes copied.
    fn linkClones(self: *DupeFinder, groups: *std.AutoHashMap(u64, SizeGroup)) !void {
        const Key = struct { dev: u64, clone_id: u64 };
        var first: std.AutoHashMapUnmanaged(Key, usize) = .empty;
        defer first.deinit(self.allocator);
        var iter = groups.valueIterator();
        while (iter.next()) |group| {
            first.clearRetainingCapacity();
            for (group.indices.items) |idx| {
                const entry = &self.files.items[idx];
                if (entry.clone_id == 0) continue;
                const gop = try first.getOrPut(self.allocator, .{ .dev = entry.dev, .clone_id = entry.clone_id });
                if (gop.found_existing) {
                    entry.clone_of = gop.value_ptr.*;
                    self.summary.clone_hash_skips += 1;
                } else {
                    gop.value_ptr.* = idx;
                }
            }
        }
    }

    /// Give every clone the hashes of the file it is a clone of.
    fn copyCloneHashes(self: *DupeFinder, size_groups: *std.AutoHashMap(u64, SizeGroup)) void {
        var iter = size_groups.valueIterator();
        while (iter.next()) |group| {
            for (group.indices.items) |idx| {
                const entry = &self.files.items[idx];
                const of = entry.clone_of orelse continue;
                entry.quick_hash = self.files.items[of].quick_hash;
                entry.hash = self.files.items[of].hash;
            }
        }
    }

    fn countCandidates(self: *DupeFinder, size_groups: *const std.AutoHashMap(u64, SizeGroup)) u64 {
        _ = self;
        var count: u64 = 0;
        var iter = size_groups.valueIterator();
        while (iter.next()) |g| {
            count += g.indices.items.len;
        }
        return count;
    }

    /// Files are indexed in the order the walk found them, which keeps a
    /// directory's files together. Hashing in that order, rather than the
    /// size map's, opens neighbouring files one after another, so the
    /// filesystem's directory and metadata caches stay warm instead of every
    /// open landing somewhere random on the disk.
    fn sortWalkOrder(indices: []usize) void {
        std.mem.sort(usize, indices, {}, std.sort.asc(usize));
    }

    fn quickHashGroups(self: *DupeFinder, size_groups: *std.AutoHashMap(u64, SizeGroup)) !void {
        // Collect all file indices that need quick hashing
        var indices_to_hash: std.ArrayListUnmanaged(usize) = .empty;
        defer indices_to_hash.deinit(self.allocator);

        var iter = size_groups.valueIterator();
        while (iter.next()) |group| {
            // A file that one read takes whole is hashed whole straight
            // away: a quick hash would cost the same open and read, and a
            // matching prefix would then open and read it a second time. The
            // open is the expensive part (on macOS every one is an Endpoint
            // Security authorization), so this halves them for small files.
            if (group.size <= @max(self.config.quick_hash_size, hasher.BUFFER_SIZE)) continue;

            for (group.indices.items) |idx| {
                if (self.files.items[idx].clone_of != null) continue;
                try indices_to_hash.append(self.allocator, idx);
            }
        }

        self.summary.quick_hash_jobs = indices_to_hash.items.len;
        self.updateProgress(.quick_hashing, 0, indices_to_hash.items.len, null);
        if (self.config.monitor) |m| {
            var bytes: u64 = 0;
            for (indices_to_hash.items) |idx| bytes +|= hasher.probeBytes(self.files.items[idx].size);
            m.bytes_total.store(bytes, .release);
        }
        if (indices_to_hash.items.len == 0) return;
        sortWalkOrder(indices_to_hash.items);

        // Hash in parallel
        const thread_count = self.config.getThreadCount();
        try parallel.parallelQuickHash(
            self.allocator,
            self.files.items,
            indices_to_hash.items,
            self.config.quick_hash_size,
            self.config.hash_algorithm,
            thread_count,
            self.progress_callback,
            self.config.monitor,
        );
    }

    fn fullHashGroups(self: *DupeFinder, size_groups: *std.AutoHashMap(u64, SizeGroup)) !void {
        self.copyCloneHashes(size_groups);
        // Collect all file indices that need full hashing
        // Only hash files with matching quick hashes (potential duplicates)
        var indices_to_hash: std.ArrayListUnmanaged(usize) = .empty;
        defer indices_to_hash.deinit(self.allocator);
        // Big candidates whose probes agree are compared chunk by chunk, set
        // by set (chunked.zig), so a pair that differs stops being read there.
        var big_members: std.ArrayListUnmanaged(usize) = .empty;
        defer big_members.deinit(self.allocator);
        var big_bounds: std.ArrayListUnmanaged(usize) = .empty;
        defer big_bounds.deinit(self.allocator);

        var iter = size_groups.valueIterator();
        while (iter.next()) |group| {
            // Build quick hash sub-groups
            var quick_groups = std.AutoHashMap([32]u8, std.ArrayListUnmanaged(usize)).init(self.allocator);
            defer {
                var qiter = quick_groups.valueIterator();
                while (qiter.next()) |list| list.deinit(self.allocator);
                quick_groups.deinit();
            }

            for (group.indices.items) |idx| {
                const entry = &self.files.items[idx];

                // Use quick hash if available, otherwise use zero hash (will be unique)
                const key = entry.quick_hash orelse @as([32]u8, @splat(0));

                const gop = try quick_groups.getOrPut(key);
                if (!gop.found_existing) {
                    gop.value_ptr.* = .empty;
                }
                try gop.value_ptr.append(self.allocator, idx);
            }

            // Collect indices that have matching quick hashes (potential duplicates)
            var qiter = quick_groups.valueIterator();
            while (qiter.next()) |indices| {
                if (indices.items.len < 2) continue; // Skip unique quick hashes

                // Pure clones are not read; the files that are read.
                var readers: usize = 0;
                for (indices.items) |idx| readers += @intFromBool(self.files.items[idx].clone_of == null);
                // Two or more big files to tell apart: chunk by chunk. (One
                // file and its clones needs its whole hash, not a comparison.)
                const as_set = group.size >= chunked.min_size and readers >= 2;
                for (indices.items) |idx| {
                    if (self.files.items[idx].clone_of != null) continue;
                    try (if (as_set) &big_members else &indices_to_hash).append(self.allocator, idx);
                }
                if (as_set) try big_bounds.append(self.allocator, big_members.items.len);
            }
        }

        const jobs = indices_to_hash.items.len + big_members.items.len;
        self.summary.full_hash_jobs = jobs;
        self.updateProgress(.full_hashing, 0, jobs, null);
        if (self.config.monitor) |m| {
            var bytes: u64 = 0;
            for (indices_to_hash.items) |idx| bytes +|= self.files.items[idx].size;
            for (big_members.items) |idx| bytes +|= self.files.items[idx].size;
            m.bytes_total.store(bytes, .release);
        }
        if (jobs == 0) return;
        const thread_count = self.config.getThreadCount();

        if (indices_to_hash.items.len > 0) {
            sortWalkOrder(indices_to_hash.items);
            try parallel.parallelFullHash(
                self.allocator,
                self.files.items,
                indices_to_hash.items,
                self.config.hash_algorithm,
                thread_count,
                self.progress_callback,
                self.config.monitor,
            );
        }
        try self.checkCancelled();

        if (big_bounds.items.len > 0) {
            const sets = try self.allocator.alloc([]const usize, big_bounds.items.len);
            defer self.allocator.free(sets);
            var begin: usize = 0;
            for (big_bounds.items, sets) |end, *set| {
                set.* = big_members.items[begin..end];
                begin = end;
            }
            const stats = try chunked.compareSets(
                self.allocator,
                self.files.items,
                sets,
                self.config.hash_algorithm,
                thread_count,
                self.config.monitor,
            );
            self.summary.dropped_early = stats.dropped_early;
        }
    }

    fn buildDuplicateGroups(self: *DupeFinder, size_groups: *std.AutoHashMap(u64, SizeGroup)) !void {
        self.copyCloneHashes(size_groups);
        // Clone classes, per group: clone id -> class number.
        var classes: std.AutoHashMapUnmanaged(u64, u32) = .empty;
        defer classes.deinit(self.allocator);
        // One size group's hashed files at a time. Equal content has equal
        // size, so each size group is grouped by full hash on its own, by
        // sorting: no map over every hashed file, no list per distinct hash.
        var hashed: std.ArrayListUnmanaged(usize) = .empty;
        defer hashed.deinit(self.allocator);

        var sg_iter = size_groups.valueIterator();
        while (sg_iter.next()) |sg| {
            hashed.clearRetainingCapacity();
            for (sg.indices.items) |idx| {
                // Only files with computed hashes
                if (self.files.items[idx].hash != null) try hashed.append(self.allocator, idx);
            }
            if (hashed.items.len < 2) continue;
            std.mem.sort(usize, hashed.items, self.files.items, struct {
                fn lessThan(files: []types.FileEntry, lhs: usize, rhs: usize) bool {
                    return std.mem.order(u8, &files[lhs].hash.?, &files[rhs].hash.?) == .lt;
                }
            }.lessThan);
            var first: usize = 0;
            while (first < hashed.items.len) {
                const hash = self.files.items[hashed.items[first]].hash.?;
                var end = first + 1;
                while (end < hashed.items.len and
                    std.mem.eql(u8, &self.files.items[hashed.items[end]].hash.?, &hash)) end += 1;
                if (end - first >= 2) try self.addGroup(hashed.items[first..end], hash, &classes);
                first = end;
            }
        }

        // Sort groups by savings (largest first). The hash breaks ties so the
        // order is total: a parallel walk reports files in no fixed order, and
        // the same disk must still produce the same report every time. An
        // index is sorted and each group moved once, not swapped about.
        const order = try self.allocator.alloc(u32, self.groups.items.len);
        defer self.allocator.free(order);
        for (order, 0..) |*o, i| o.* = @intCast(i);
        std.mem.sort(u32, order, self.groups.items, struct {
            fn lessThan(groups: []const types.DuplicateGroup, lhs: u32, rhs: u32) bool {
                const a = &groups[lhs];
                const b = &groups[rhs];
                if (a.savings != b.savings) return a.savings > b.savings;
                return std.mem.order(u8, &a.hash, &b.hash) == .lt;
            }
        }.lessThan);
        var sorted = try std.ArrayListUnmanaged(types.DuplicateGroup).initCapacity(self.allocator, order.len);
        for (order) |i| sorted.appendAssumeCapacity(self.groups.items[i]);
        self.groups.deinit(self.allocator);
        self.groups = sorted;
    }

    /// A duplicate group of `members` (indices into `files`, all of one
    /// content), unless its size is outside the configured window.
    fn addGroup(self: *DupeFinder, members: []usize, hash: [32]u8, classes: *std.AutoHashMapUnmanaged(u64, u32)) !void {
        const size = self.files.items[members[0]].size;

        // Under directory analysis the walk ignored the size window (see
        // scan); it is applied here so the file groups are unchanged.
        if (!self.config.sizeInRange(size)) return;

        var group = types.DuplicateGroup.init(self.allocator, size, hash);
        errdefer group.deinit();

        // Oldest first, path as the tie-break: consumers present the first
        // file as the one to keep, and "keep the oldest" should not depend
        // on the order the walk happened to visit things in.
        std.sort.heap(usize, members, self.files.items, struct {
            fn lessThan(files: []types.FileEntry, lhs: usize, rhs: usize) bool {
                if (files[lhs].mtime != files[rhs].mtime) return files[lhs].mtime < files[rhs].mtime;
                return std.mem.order(u8, files[lhs].path, files[rhs].path) == .lt;
            }
        }.lessThan);

        // A clone id shared by two or more files of the group is a clone
        // class, and so is one whose blocks a file outside the scan also
        // holds, even with one file here; such a class carries
        // `types.clone_elsewhere_bit`. The group numbers its classes from 1,
        // in file order. Most groups hold no clone, and clearing the map
        // costs what the largest group before made it, so it is only touched
        // for a group with one.
        const has_clones = for (members) |idx| {
            if (self.files.items[idx].clone_id != 0) break true;
        } else false;
        if (has_clones) {
            if (classes.capacity() > 8 * members.len + 64) classes.clearAndFree(self.allocator) else classes.clearRetainingCapacity();
            for (members) |idx| {
                const id = self.files.items[idx].clone_id;
                if (id == 0) continue;
                const gop = try classes.getOrPut(self.allocator, id);
                // 1 = a class: shared here, or held elsewhere too.
                gop.value_ptr.* = if (gop.found_existing or self.files.items[idx].clone_elsewhere) 1 else 0;
            }
            var it = classes.valueIterator();
            while (it.next()) |v| v.* = if (v.* == 1) std.math.maxInt(u32) else 0;
        }
        var next_class: u32 = 1;
        try group.files.ensureTotalCapacity(self.allocator, members.len);
        try group.file_infos.ensureTotalCapacity(self.allocator, members.len);
        for (members) |idx| {
            const entry = &self.files.items[idx];
            var class: u32 = 0;
            if (has_clones and entry.clone_id != 0) {
                const slot = classes.getPtr(entry.clone_id).?;
                if (slot.* == std.math.maxInt(u32)) {
                    slot.* = next_class | if (entry.clone_elsewhere) types.clone_elsewhere_bit else 0;
                    next_class += 1;
                }
                class = slot.*;
            }
            try group.addFileWithClone(entry.path, entry.mtime, class);
        }

        try self.groups.append(self.allocator, group);
    }

    fn checkCancelled(self: *const DupeFinder) error{Cancelled}!void {
        if (self.config.monitor) |m| {
            if (m.cancelled()) return error.Cancelled;
        }
    }

    fn updateProgress(self: *DupeFinder, phase: types.Progress.Phase, processed: u64, total: u64, file: ?[]const u8) void {
        if (self.config.monitor) |m| {
            m.enter(switch (phase) {
                .scanning => .scanning,
                .size_grouping => .size_grouping,
                .quick_hashing => .quick_hashing,
                .full_hashing => .full_hashing,
                .reporting => .analyzing,
                .done => .done,
            }, total);
        }
        self.progress.phase = phase;
        self.progress.files_processed = processed;
        self.progress.files_total = total;
        self.progress.current_file = file;

        if (self.progress_callback) |cb| cb(&self.progress);
    }
};

/// The roots to walk: each by its real path (realpath.zig), in the order
/// given, leaving out any that another root already covers. Every string is owned;
/// free with `realpath.freeAll`.
/// See `DupeFinder.coveringRoots`; shared with the disk-space scan.
/// Mark the files whose APFS data stream has more holders on the volume than
/// the scan listed (`FileEntry.clone_elsewhere`): the others are files it
/// skipped, excluded or never reached, so deleting every listed holder frees
/// nothing while they exist. The hard links of one inode are one holder.
pub fn markClonesHeldElsewhere(allocator: std.mem.Allocator, files: []types.FileEntry) !void {
    const Key = struct { dev: u64, clone_id: u64 };
    var listed: std.AutoHashMapUnmanaged(Key, u32) = .empty;
    defer listed.deinit(allocator);
    for (files) |entry| {
        if (entry.clone_refs < 2 or entry.clone_id == 0 or entry.link_of != null) continue;
        const gop = try listed.getOrPut(allocator, .{ .dev = entry.dev, .clone_id = entry.clone_id });
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
    }
    if (listed.count() == 0) return;
    for (files) |*entry| {
        if (entry.clone_refs < 2 or entry.clone_id == 0) continue;
        const holders = listed.get(.{ .dev = entry.dev, .clone_id = entry.clone_id }) orelse continue;
        entry.clone_elsewhere = entry.clone_refs > holders;
    }
}

pub fn coveringRootsOf(allocator: std.mem.Allocator, paths: []const []const u8) ![][]u8 {
    const canonical = try allocator.alloc(?[]u8, paths.len);
    @memset(canonical, null);
    defer {
        for (canonical) |c| if (c) |owned| allocator.free(owned);
        allocator.free(canonical);
    }
    for (paths, canonical) |path, *slot| {
        slot.* = try realpath.of(allocator, path);
    }

    var kept: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (kept.items) |p| allocator.free(p);
        kept.deinit(allocator);
    }

    outer: for (paths, 0..) |path, i| {
        // Unresolvable (missing, unreadable): keep it so the walk fails
        // and the failure is counted where callers already look for it.
        const mine = canonical[i] orelse {
            try kept.append(allocator, try allocator.dupe(u8, path));
            continue;
        };
        for (canonical, 0..) |maybe_other, j| {
            const other = maybe_other orelse continue;
            if (i == j) continue;
            // zig-lens-ignore: EQL-FOR-SECRETS filesystem paths, not secrets
            const same = std.mem.eql(u8, mine, other);
            // Of two identical roots the first one wins.
            if (same and j < i) continue :outer;
            if (!same and isInside(mine, other)) continue :outer;
        }
        try kept.append(allocator, try allocator.dupe(u8, mine));
    }
    return kept.toOwnedSlice(allocator);
}

/// True if canonical path `inner` lies strictly inside canonical path `outer`.
fn isInside(inner: []const u8, outer: []const u8) bool {
    // zig-lens-ignore: EQL-FOR-SECRETS filesystem paths, not secrets
    if (@import("filters.zig").isRoot(outer)) return inner.len > outer.len and std.mem.startsWith(u8, inner, outer);
    return inner.len > outer.len + 1 and
        inner[outer.len] == '/' and
        std.mem.startsWith(u8, inner, outer);
}

/// Convenience function to find duplicates
pub fn findDuplicates(
    allocator: std.mem.Allocator,
    paths: []const []const u8,
    config: types.Config,
) !DupeFinder {
    var finder = DupeFinder.init(allocator, config);
    try finder.scan(paths);
    return finder;
}

// ============================================================================
// Tests
// ============================================================================

test "DupeFinder initialization" {
    const allocator = std.testing.allocator;
    var finder = DupeFinder.init(allocator, .{});
    defer finder.deinit();

    try std.testing.expectEqual(@as(usize, 0), finder.getGroups().len);
}

test "DupeFinder empty scan" {
    const allocator = std.testing.allocator;
    var finder = DupeFinder.init(allocator, .{});
    defer finder.deinit();

    // Scan non-existent path - should handle gracefully
    finder.scan(&.{"/nonexistent/path/zdedupe_test_12345"}) catch {};

    const summary = finder.getSummary();
    try std.testing.expectEqual(@as(u64, 0), summary.duplicate_groups);
    // The failure is reported through the API, not printed to stderr.
    try std.testing.expectEqual(@as(u64, 1), finder.getFailedPathCount());
}

test "different files macOS keeps compressed are never one group; copies of one are" {
    const Scratch = @import("testing_scratch.zig").Scratch;
    if (comptime !Scratch.can_compress) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var scratch = try Scratch.init(allocator, "dedupe-compressed");
    defer scratch.deinit();

    // Below 64 KiB a file is hashed whole at once; above it, a matching first
    // block sends it to the full hash. Both ways, by content.
    for ([_]usize{ 8_360, 200_000 }) |size| {
        const content = try allocator.alloc(u8, size);
        defer allocator.free(content);
        @memset(content, 'k');
        var name_buf: [32]u8 = undefined;
        try scratch.writeCompressed(try std.fmt.bufPrint(&name_buf, "{d}-a", .{size}), content);
        try scratch.writeFile(try std.fmt.bufPrint(&name_buf, "{d}-a-plain", .{size}), content);
        content[size - 1] = 'x';
        try scratch.writeCompressed(try std.fmt.bufPrint(&name_buf, "{d}-b", .{size}), content);
        content[size - 2] = 'y';
        try scratch.writeCompressed(try std.fmt.bufPrint(&name_buf, "{d}-c", .{size}), content);
    }
    var finder = DupeFinder.init(allocator, .{});
    defer finder.deinit();
    try finder.scan(&.{scratch.path});
    try std.testing.expectEqual(@as(usize, 2), finder.getGroups().len);
    for (finder.getGroups()) |group| {
        try std.testing.expectEqual(@as(usize, 2), group.file_infos.items.len);
        for (group.file_infos.items) |f| {
            try std.testing.expect(std.mem.endsWith(u8, f.path, "-a") or std.mem.endsWith(u8, f.path, "-a-plain"));
        }
    }
}

test "a sparse disk image and its dense copy are duplicates; a same-size image that differs is rejected by the probe" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Scratch = @import("testing_scratch.zig").Scratch;
    const allocator = std.testing.allocator;
    var scratch = try Scratch.init(allocator, "dedupe-sparse");
    defer scratch.deinit();

    const size: u64 = hasher.probe_sample_min + 4 * 1024 * 1024;
    const header: [4096]u8 = @splat('h');
    const sampled = ((size - 4096) / hasher.probeSamples(size) * 3) & ~@as(u64, 4095);
    const one: [4096]u8 = @splat('1');
    const two: [4096]u8 = @splat('2');
    try scratch.makeDir("vm");
    try scratch.writeSparse("vm/a.img", size, &.{ .{ .offset = 0, .data = &header }, .{ .offset = sampled, .data = &one } });
    try scratch.writeSparse("vm/other.img", size, &.{ .{ .offset = 0, .data = &header }, .{ .offset = sampled, .data = &two } });

    // The dense equivalent of a.img.
    const content = try allocator.alloc(u8, size);
    defer allocator.free(content);
    @memset(content, 0);
    @memcpy(content[0..header.len], &header);
    @memcpy(content[sampled..][0..one.len], &one);
    try scratch.writeFile("vm/a-dense.img", content);

    var monitor: types.Monitor = .{};
    var finder = DupeFinder.init(allocator, .{ .monitor = &monitor });
    defer finder.deinit();
    try finder.scan(&.{scratch.path});

    const groups = finder.getGroups();
    try std.testing.expectEqual(@as(usize, 1), groups.len);
    try std.testing.expectEqual(@as(usize, 2), groups[0].count());
    try std.testing.expectEqual(hasher.hashBytesBlake3(content), groups[0].hash);
    for (groups[0].files.items) |path| try std.testing.expect(std.mem.indexOf(u8, path, "other.img") == null);
    // All three were probed; only the two whose probes matched were read whole.
    try std.testing.expectEqual(@as(u64, 3), finder.getSummary().quick_hash_jobs);
    try std.testing.expectEqual(@as(u64, 2), finder.getSummary().full_hash_jobs);
}

test "cloud placeholders are counted and never compared" {
    const allocator = std.testing.allocator;
    var finder = DupeFinder.init(allocator, .{});
    defer finder.deinit();
    // Three same-size files, two of them dataless: only one is left, so no
    // size group forms and nothing would be read.
    for ([_]bool{ true, true, false }, 0..) |dataless, i| {
        try finder.files.append(allocator, .{
            .path = "x",
            .size = 4096,
            .inode = i + 1,
            .dev = 1,
            .mtime = 0,
            .hash = null,
            .quick_hash = null,
            .dataless = dataless,
        });
    }
    var groups = try finder.groupBySize();
    defer {
        var it = groups.valueIterator();
        while (it.next()) |g| g.deinit();
        groups.deinit();
    }
    try std.testing.expectEqual(@as(u32, 0), groups.count());
    try std.testing.expectEqual(@as(u64, 2), finder.summary.dataless_skipped);
    try std.testing.expectEqual(@as(u64, 8192), finder.summary.dataless_bytes);
}

extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: u32) c_int;

test "APFS clones are read once, share a clone class, and count as one copy" {
    if (comptime !builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const Scratch = @import("testing_scratch.zig").Scratch;
    const allocator = std.testing.allocator;
    var scratch = try Scratch.init(allocator, "dedupe-clones");
    defer scratch.deinit();

    const data: [200 * 1024]u8 = @splat('c');
    try scratch.writeFile("orig", &data);
    try scratch.writeFile("copy", &data);
    const orig = try scratch.joinZ("orig");
    defer allocator.free(orig);
    const clone = try scratch.joinZ("clone");
    defer allocator.free(clone);
    // Not APFS (or no clone support): nothing to test here.
    if (clonefile(orig, clone, 0) != 0) return error.SkipZigTest;

    var finder = DupeFinder.init(allocator, .{});
    defer finder.deinit();
    try finder.scan(&.{scratch.path});

    const groups = finder.getGroups();
    try std.testing.expectEqual(@as(usize, 1), groups.len);
    try std.testing.expectEqual(@as(usize, 3), groups[0].count());
    // The clone and its original hold one copy of the data, the plain copy
    // another: deleting all but one frees one file's worth.
    try std.testing.expectEqual(@as(u64, data.len), groups[0].savings);
    try std.testing.expectEqual(@as(u64, 1), groups[0].cloneFiles());
    var classes: [3]u32 = undefined;
    for (groups[0].file_infos.items, &classes) |info, *class| {
        const name = std.fs.path.basename(info.path);
        class.* = info.clone_class;
        if (std.mem.eql(u8, name, "copy")) try std.testing.expectEqual(@as(u32, 0), info.clone_class);
        if (!std.mem.eql(u8, name, "copy")) try std.testing.expectEqual(@as(u32, 1), info.clone_class);
    }
    // The clone's hash came from its original, not from a read.
    try std.testing.expectEqual(@as(u64, 1), finder.getSummary().clone_hash_skips);
    try std.testing.expectEqual(@as(u64, 2), finder.getSummary().full_hash_jobs);
}

test "a folder that is an APFS clone of another takes no space of its own in their identical set" {
    if (comptime !builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const Scratch = @import("testing_scratch.zig").Scratch;
    const allocator = std.testing.allocator;
    var scratch = try Scratch.init(allocator, "dedupe-clone-dir");
    defer scratch.deinit();

    const big: [200 * 1024]u8 = @splat('b');
    const small: [50 * 1024]u8 = @splat('s');
    for ([_][]const u8{ "orig", "copy" }) |dir| {
        try scratch.makeDir(dir);
        const a = try std.fmt.allocPrint(allocator, "{s}/a.bin", .{dir});
        defer allocator.free(a);
        const b = try std.fmt.allocPrint(allocator, "{s}/b.bin", .{dir});
        defer allocator.free(b);
        try scratch.writeFile(a, &big);
        try scratch.writeFile(b, &small);
    }
    const orig = try scratch.joinZ("orig");
    defer allocator.free(orig);
    const clone = try scratch.joinZ("clone");
    defer allocator.free(clone);
    // Not APFS (or no clone support): nothing to test here.
    if (clonefile(orig, clone, 0) != 0) return error.SkipZigTest;

    var finder = DupeFinder.init(allocator, .{ .analyze_dirs = true });
    defer finder.deinit();
    try finder.scan(&.{scratch.path});

    const analysis = finder.getDirAnalysis().?;
    try std.testing.expectEqual(@as(usize, 1), analysis.identical_sets.len);
    const set = analysis.identical_sets[0];
    try std.testing.expectEqual(@as(usize, 3), set.dirs.len);
    try std.testing.expectEqual(@as(u64, big.len + small.len), set.bytes);
    // Sorted by path: clone, copy, orig. orig shares every block with clone.
    try std.testing.expect(std.mem.endsWith(u8, set.dirs[0].path, "/clone"));
    try std.testing.expectEqual(@as(u32, 1), set.dirs[0].storage_class);
    try std.testing.expectEqual(@as(u32, 2), set.dirs[1].storage_class);
    try std.testing.expectEqual(@as(u32, 1), set.dirs[2].storage_class);
    // Three copies in two storage classes: one copy's worth to reclaim.
    try std.testing.expectEqual(set.bytes, set.reclaimable);
}

test "a folder that is an APFS clone of another in part frees only its own files" {
    if (comptime !builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const Scratch = @import("testing_scratch.zig").Scratch;
    const allocator = std.testing.allocator;
    var scratch = try Scratch.init(allocator, "dedupe-part-clone");
    defer scratch.deinit();

    // merged/ and stripped/ hold the same two files; stripped/big.so is a
    // clone of merged/big.so (an Android build's strip step that had nothing
    // to strip), stripped/small.so a copy of its own.
    const big: [300 * 1024]u8 = @splat('b');
    const small: [40 * 1024]u8 = @splat('s');
    try scratch.makeDir("merged");
    try scratch.makeDir("stripped");
    try scratch.writeFile("merged/big.so", &big);
    try scratch.writeFile("merged/small.so", &small);
    try scratch.writeFile("stripped/small.so", &small);
    const from = try scratch.joinZ("merged/big.so");
    defer allocator.free(from);
    const to = try scratch.joinZ("stripped/big.so");
    defer allocator.free(to);
    if (clonefile(from, to, 0) != 0) return error.SkipZigTest;

    var finder = DupeFinder.init(allocator, .{ .analyze_dirs = true });
    defer finder.deinit();
    try finder.scan(&.{scratch.path});

    const analysis = finder.getDirAnalysis().?;
    try std.testing.expectEqual(@as(usize, 1), analysis.identical_sets.len);
    const set = analysis.identical_sets[0];
    try std.testing.expectEqual(@as(u64, big.len + small.len), set.bytes);
    // merged/ first in path order: it brings both files, stripped/ only its
    // own copy of the small one. Deleting stripped/ frees just that.
    try std.testing.expectEqual(@as(u64, big.len + small.len), set.dirs[0].own_bytes);
    try std.testing.expectEqual(@as(u64, small.len), set.dirs[1].own_bytes);
    try std.testing.expect(set.dirs[0].storage_class != set.dirs[1].storage_class);
    try std.testing.expectEqual(@as(u64, small.len), set.reclaimable);
}

test "a copy whose blocks a file outside the scan also holds frees nothing, as a file or in its folder" {
    if (comptime !builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const Scratch = @import("testing_scratch.zig").Scratch;
    const allocator = std.testing.allocator;
    var scratch = try Scratch.init(allocator, "dedupe-clone-elsewhere");
    defer scratch.deinit();

    // work/a and work/b hold the same two files. work/a/big.bin is a clone
    // of outside/big.bin, which the scan of work/ never lists (as with a
    // framework Xcode cloned into DerivedData).
    const big: [300 * 1024]u8 = @splat('b');
    const small: [40 * 1024]u8 = @splat('s');
    for ([_][]const u8{ "outside", "work", "work/a", "work/b" }) |dir| try scratch.makeDir(dir);
    try scratch.writeFile("outside/big.bin", &big);
    try scratch.writeFile("work/a/small.bin", &small);
    try scratch.writeFile("work/b/big.bin", &big);
    try scratch.writeFile("work/b/small.bin", &small);
    const from = try scratch.joinZ("outside/big.bin");
    defer allocator.free(from);
    const to = try scratch.joinZ("work/a/big.bin");
    defer allocator.free(to);
    if (clonefile(from, to, 0) != 0) return error.SkipZigTest;
    const root = try std.fmt.allocPrint(allocator, "{s}/work", .{scratch.path});
    defer allocator.free(root);

    var finder = DupeFinder.init(allocator, .{ .analyze_dirs = true });
    defer finder.deinit();
    try finder.scan(&.{root});

    // The big pair: keeping work/a's clone costs nothing, so deleting
    // work/b's copy frees its size, and nothing more is there to free.
    var big_group: ?*const types.DuplicateGroup = null;
    for (finder.getGroups()) |*g| {
        if (g.size == big.len) big_group = g;
    }
    const group = big_group.?;
    try std.testing.expectEqual(@as(u64, big.len), group.savings);
    try std.testing.expectEqual(@as(u64, 0), group.cloneFiles());
    for (group.file_infos.items) |info| {
        const in_a = std.mem.indexOf(u8, info.path, "/work/a/") != null;
        try std.testing.expectEqual(in_a, info.clone_class & types.clone_elsewhere_bit != 0);
    }

    // As folders: work/a brings only its small file; deleting it frees that.
    const analysis = finder.getDirAnalysis().?;
    try std.testing.expectEqual(@as(usize, 1), analysis.identical_sets.len);
    const set = analysis.identical_sets[0];
    try std.testing.expect(std.mem.endsWith(u8, set.dirs[0].path, "/work/a"));
    try std.testing.expectEqual(@as(u64, small.len), set.dirs[0].own_bytes);
    try std.testing.expectEqual(@as(u64, big.len + small.len), set.dirs[1].own_bytes);
    try std.testing.expectEqual(@as(u64, small.len), set.reclaimable);
}

test "an overlap list cut to the largest pairs says so" {
    const Scratch = @import("testing_scratch.zig").Scratch;
    const allocator = std.testing.allocator;
    var scratch = try Scratch.init(allocator, "dedupe-overlap-cap");
    defer scratch.deinit();

    // a/ and b/ share three files and each has one of its own; so do c/ and
    // d/, with other content: two overlapping pairs.
    for ([_][]const u8{ "a", "b", "c", "d" }) |dir| try scratch.makeDir(dir);
    for ([_][2][]const u8{ .{ "a", "b" }, .{ "c", "d" } }) |pair| {
        for (0..3) |i| {
            var data: [8 * 1024]u8 = @splat(@intCast('0' + i));
            data[0] = pair[0][0];
            for (pair) |dir| {
                const name = try std.fmt.allocPrint(allocator, "{s}/shared{d}.bin", .{ dir, i });
                defer allocator.free(name);
                try scratch.writeFile(name, &data);
            }
        }
        for (pair) |dir| {
            const name = try std.fmt.allocPrint(allocator, "{s}/own.bin", .{dir});
            defer allocator.free(name);
            const own: [4 * 1024]u8 = @splat(dir[0]);
            try scratch.writeFile(name, &own);
        }
    }

    var all = DupeFinder.init(allocator, .{ .analyze_dirs = true });
    defer all.deinit();
    try all.scan(&.{scratch.path});
    try std.testing.expectEqual(@as(usize, 2), all.getDirAnalysis().?.overlaps.len);
    try std.testing.expect(!all.getDirAnalysis().?.overlaps_capped);

    var one = DupeFinder.init(allocator, .{ .analyze_dirs = true, .max_overlaps = 1 });
    defer one.deinit();
    try one.scan(&.{scratch.path});
    try std.testing.expectEqual(@as(usize, 1), one.getDirAnalysis().?.overlaps.len);
    try std.testing.expect(one.getDirAnalysis().?.overlaps_capped);
}

test "a root given through a link is walked by its real path, and so is an exclude" {
    const allocator = std.testing.allocator;
    const Scratch = @import("testing_scratch.zig").Scratch;
    var scratch = try Scratch.init(allocator, "dedupe-link");
    defer scratch.deinit();
    try scratch.makeDir("real");
    try scratch.makeDir("real/skip");
    try scratch.writeFile("real/one.txt", "the same bytes");
    try scratch.writeFile("real/two.txt", "the same bytes");
    try scratch.writeFile("real/skip/three.txt", "the same bytes");
    try scratch.symLink("real", "link");
    const link = try scratch.join("link");
    defer allocator.free(link);
    const real_root = try scratch.join("real");
    defer allocator.free(real_root);
    // The exclude is spelled through the link too.
    const skip = try scratch.join("link/skip");
    defer allocator.free(skip);

    var finder = DupeFinder.init(allocator, .{ .min_size = 0, .exclude_paths = &.{skip} });
    defer finder.deinit();
    try finder.scan(&.{link});
    const groups = finder.getGroups();
    try std.testing.expectEqual(@as(usize, 1), groups.len);
    try std.testing.expectEqual(@as(usize, 2), groups[0].count());
    for (groups[0].file_infos.items) |info| {
        try std.testing.expect(std.mem.startsWith(u8, info.path, real_root));
        try std.testing.expect(info.path[real_root.len] == '/');
    }
}

test "a folder given again under the Data volume's mount point is walked once, by its firmlinked path (macOS)" {
    const allocator = std.testing.allocator;
    const Scratch = @import("testing_scratch.zig").Scratch;
    var scratch = try Scratch.init(allocator, "dedupe-firmlink");
    defer scratch.deinit();
    try scratch.makeDir("real");
    try scratch.writeFile("real/one.txt", "the same bytes");
    try scratch.writeFile("real/two.txt", "the same bytes");
    const real_root = try scratch.join("real");
    defer allocator.free(real_root);
    const mounted = try @import("testing_scratch.zig").dataVolumeSpelling(allocator, real_root) orelse return error.SkipZigTest;
    defer allocator.free(mounted);

    var finder = DupeFinder.init(allocator, .{ .min_size = 0 });
    defer finder.deinit();
    try finder.scan(&.{ mounted, real_root });
    const groups = finder.getGroups();
    try std.testing.expectEqual(@as(usize, 1), groups.len);
    try std.testing.expectEqual(@as(usize, 2), groups[0].count());
    for (groups[0].file_infos.items) |info| {
        try std.testing.expect(std.mem.startsWith(u8, info.path, real_root));
        try std.testing.expect(info.path[real_root.len] == '/');
    }
}
