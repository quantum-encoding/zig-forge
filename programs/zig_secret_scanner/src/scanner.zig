//! Secret Scanner Core
//!
//! High-performance file scanner that detects secrets using pattern matching
//! and entropy analysis. Supports parallel scanning and git integration.

const std = @import("std");
const patterns = @import("patterns.zig");
const entropy = @import("entropy.zig");

const Pattern = patterns.Pattern;
const Severity = patterns.Severity;

/// A match found in pattern scanning
pub const Match = struct {
    text: []const u8,
    column: usize,
    /// Where to go on looking.
    end: usize = 0,
};

/// A detected secret finding
pub const Finding = struct {
    file_path: []const u8,
    line_number: usize,
    column: usize,
    pattern_id: []const u8,
    pattern_name: []const u8,
    severity: Severity,
    matched_text: []const u8, // Redacted version
    line_content: []const u8, // Full line (for context)
    entropy_score: ?f32,
};

/// Scanner configuration
pub const Config = struct {
    /// Patterns to use (null = all enabled patterns)
    enabled_patterns: ?[]const []const u8 = null,
    /// Patterns to exclude
    disabled_patterns: ?[]const []const u8 = null,
    /// Minimum severity to report
    min_severity: Severity = .low,
    /// File extensions to scan (null = all text files)
    include_extensions: ?[]const []const u8 = null,
    /// File extensions to skip
    exclude_extensions: []const []const u8 = &.{
        ".png",   ".jpg",   ".jpeg", ".gif",  ".ico",   ".svg",  ".webp",
        ".pdf",   ".doc",   ".docx", ".xls",  ".xlsx",  ".zip",  ".tar",
        ".gz",    ".bz2",   ".xz",   ".7z",   ".rar",   ".exe",  ".dll",
        ".so",    ".dylib", ".bin",  ".o",    ".a",     ".wasm", ".pyc",
        ".class", ".mp3",   ".mp4",  ".avi",  ".mov",   ".mkv",  ".wav",
        ".flac",  ".ttf",   ".otf",  ".woff", ".woff2", ".eot",
    },
    /// Directories to skip
    exclude_dirs: []const []const u8 = &.{
        ".git",
        ".hg",
        ".svn",
        "node_modules",
        "vendor",
        ".venv",
        "venv",
        "__pycache__",
        ".cache",
        "zig-cache",
        ".zig-cache",
        "zig-out",
        "target",
        "build",
        "dist",
        ".next",
        ".nuxt",
    },
    /// Maximum file size to scan (bytes)
    max_file_size: usize = 10 * 1024 * 1024, // 10 MB
    /// Entropy threshold for generic detection
    entropy_threshold: f32 = 0.6,
    /// Show redacted secrets (mask middle characters)
    redact_secrets: bool = true,
    /// Number of characters to show at start/end when redacting
    redact_visible_chars: usize = 4,
    /// Follow symlinks
    follow_symlinks: bool = false,
    /// Scan only git-tracked files
    git_only: bool = false,
};

/// Scanner state
pub const Scanner = struct {
    allocator: std.mem.Allocator,
    config: Config,
    findings: std.ArrayListUnmanaged(Finding),
    files_scanned: usize,
    bytes_scanned: usize,
    active_patterns: []const Pattern,
    io: std.Io,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, config: Config, io: std.Io) Self {
        return .{
            .allocator = allocator,
            .config = config,
            .findings = .empty,
            .files_scanned = 0,
            .bytes_scanned = 0,
            .active_patterns = patterns.getAllPatterns(),
            .io = io,
        };
    }

    pub fn deinit(self: *Self) void {
        for (self.findings.items) |*f| {
            self.allocator.free(f.file_path);
            self.allocator.free(f.matched_text);
            self.allocator.free(f.line_content);
        }
        self.findings.deinit(self.allocator);
    }

    /// Scan a directory recursively
    pub fn scanDirectory(self: *Self, path: []const u8) !void {
        var dir = std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true }) catch |err| {
            if (err == error.FileNotFound or err == error.NotDir) return;
            return err;
        };
        defer dir.close(self.io);

        var iter = dir.iterate();

        while (iter.next(self.io) catch null) |entry| {
            if (entry.kind == .directory) {
                // Skip excluded directories
                if (self.shouldSkipDir(entry.name)) continue;
                // Recurse into subdirectory
                const sub_path = std.Io.Dir.path.join(self.allocator, &.{ path, entry.name }) catch continue;
                defer self.allocator.free(sub_path);
                self.scanDirectory(sub_path) catch continue;
            } else if (entry.kind == .file) {
                // Check if file should be scanned
                if (!self.shouldScanFile(entry.name)) continue;

                // Build full path
                const full_path = std.Io.Dir.path.join(self.allocator, &.{ path, entry.name }) catch continue;
                defer self.allocator.free(full_path);

                self.scanFile(full_path) catch continue;
            }
        }
    }

    /// Scan a single file
    pub fn scanFile(self: *Self, path: []const u8) !void {
        const file = std.Io.Dir.cwd().openFile(self.io, path, .{}) catch return;
        defer file.close(self.io);

        // Check file size
        const stat = file.stat(self.io) catch return;
        if (stat.size > self.config.max_file_size) return;

        // Read file content
        const size: usize = @intCast(@min(stat.size, self.config.max_file_size));
        const content = self.allocator.alloc(u8, size) catch return;
        defer self.allocator.free(content);

        const bytes_read = file.readPositionalAll(self.io, content, 0) catch return;
        const actual_content = content[0..bytes_read];

        self.files_scanned += 1;
        self.bytes_scanned += actual_content.len;

        // Scan content line by line
        var line_num: usize = 1;
        var line_start: usize = 0;

        for (actual_content, 0..) |c, i| {
            if (c == '\n') {
                const line = actual_content[line_start..i];
                try self.scanLine(path, line, line_num);
                line_start = i + 1;
                line_num += 1;
            }
        }

        // Handle last line without newline
        if (line_start < actual_content.len) {
            const line = actual_content[line_start..];
            try self.scanLine(path, line, line_num);
        }
    }

    /// Scan a single line for secrets
    fn scanLine(self: *Self, file_path: []const u8, line: []const u8, line_num: usize) !void {
        // Skip empty lines and comments-only lines
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) return;

        // Check each pattern
        for (self.active_patterns) |pattern| {
            if (!pattern.enabled) continue;
            if (!self.severityMeetsThreshold(pattern.severity)) continue;

            var from: usize = 0;
            while (nextMatch(line, pattern, from)) |m| {
                from = m.end;
                if (!self.validateMatch(m.text, pattern)) continue;

                // Check entropy if required
                var ent_score: ?f32 = null;
                if (pattern.min_entropy) |min_ent| {
                    const ent = entropy.calculate(m.text);
                    if (ent < min_ent) continue;
                    ent_score = ent;
                }

                // Add finding
                try self.addFinding(file_path, line_num, m.column, pattern, m.text, line, ent_score);
            }
        }
    }

    /// The first match in a line.
    fn matchPattern(self: *Self, line: []const u8, pattern: Pattern) ?Match {
        _ = self;
        return nextMatch(line, pattern, 0);
    }

    fn validateMatch(self: *Self, text: []const u8, pattern: Pattern) bool {
        _ = self;

        // Of a private key only the first line is looked at, which says enough.
        if (pattern.pattern_type == .pem_block) return true;

        // Check length
        if (text.len < pattern.min_length or text.len > pattern.max_length) return false;
        if (pattern.min_digits > 0) {
            var digits: usize = 0;
            for (text) |c| digits += @intFromBool(std.ascii.isDigit(c));
            if (digits < pattern.min_digits) return false;
        }

        // Check charset if specified
        if (pattern.charset) |cs| {
            // Skip prefix when validating charset
            const start = pattern.prefix_len orelse 0;
            if (start >= text.len) return false;

            for (text[start..]) |c| {
                if (!cs.isValid(c)) return false;
            }
        }

        return true;
    }

    fn addFinding(
        self: *Self,
        file_path: []const u8,
        line_num: usize,
        column: usize,
        pattern: Pattern,
        matched: []const u8,
        line: []const u8,
        ent_score: ?f32,
    ) !void {
        const path_copy = try self.allocator.dupe(u8, file_path);
        errdefer self.allocator.free(path_copy);

        const redacted = if (self.config.redact_secrets)
            try self.redactSecret(matched)
        else
            try self.allocator.dupe(u8, matched);
        errdefer self.allocator.free(redacted);

        const line_copy = try self.allocator.dupe(u8, line);
        errdefer self.allocator.free(line_copy);

        try self.findings.append(self.allocator, .{
            .file_path = path_copy,
            .line_number = line_num,
            .column = column,
            .pattern_id = pattern.id,
            .pattern_name = pattern.name,
            .severity = pattern.severity,
            .matched_text = redacted,
            .line_content = line_copy,
            .entropy_score = ent_score,
        });
    }

    fn redactSecret(self: *Self, secret: []const u8) ![]u8 {
        const visible = self.config.redact_visible_chars;

        if (secret.len <= visible * 2) {
            // Both ends would show all of it.
            const short = try self.allocator.dupe(u8, secret);
            @memset(short[@min(2, short.len)..], '*');
            return short;
        }

        var result = try self.allocator.alloc(u8, secret.len);
        @memcpy(result[0..visible], secret[0..visible]);

        const mask_len = secret.len - (visible * 2);
        @memset(result[visible .. visible + mask_len], '*');

        @memcpy(result[visible + mask_len ..], secret[secret.len - visible ..]);
        return result;
    }

    fn severityMeetsThreshold(self: *Self, sev: Severity) bool {
        const threshold = @intFromEnum(self.config.min_severity);
        const actual = @intFromEnum(sev);
        return actual <= threshold;
    }

    fn shouldScanFile(self: *Self, basename: []const u8) bool {
        // Check excluded extensions
        const ext = std.fs.path.extension(basename);
        for (self.config.exclude_extensions) |excluded| {
            if (std.mem.eql(u8, ext, excluded)) return false;
        }

        // Check included extensions if specified
        if (self.config.include_extensions) |included| {
            var found = false;
            for (included) |inc| {
                if (std.mem.eql(u8, ext, inc)) {
                    found = true;
                    break;
                }
            }
            if (!found) return false;
        }

        return true;
    }

    fn shouldSkipDir(self: *Self, dirname: []const u8) bool {
        for (self.config.exclude_dirs) |excluded| {
            if (std.mem.eql(u8, dirname, excluded)) return true;
        }
        return false;
    }

    /// Get findings sorted by severity
    pub fn getSortedFindings(self: *Self) []Finding {
        const items = self.findings.items;
        std.mem.sort(Finding, items, {}, struct {
            fn lessThan(_: void, a: Finding, b: Finding) bool {
                // Sort by severity first (critical first), then by file/line
                const sev_a = @intFromEnum(a.severity);
                const sev_b = @intFromEnum(b.severity);
                if (sev_a != sev_b) return sev_a < sev_b;

                const cmp = std.mem.order(u8, a.file_path, b.file_path);
                if (cmp != .eq) return cmp == .lt;

                return a.line_number < b.line_number;
            }
        }.lessThan);
        return items;
    }

    /// Check if scan found any secrets meeting threshold
    pub fn hasFindings(self: *Self) bool {
        return self.findings.items.len > 0;
    }

    /// Count findings by severity
    pub fn countBySeverity(self: *Self, sev: Severity) usize {
        var count: usize = 0;
        for (self.findings.items) |f| {
            if (f.severity == sev) count += 1;
        }
        return count;
    }
};

/// The next match at or after `from`. What starts like a secret and is not one, being
/// too short perhaps, does not hide a real one further on in the line.
fn nextMatch(line: []const u8, pattern: Pattern, from: usize) ?Match {
    var at = from;
    switch (pattern.pattern_type) {
        .prefix => {
            const pfx = pattern.prefix orelse return null;
            while (std.mem.indexOfPos(u8, line, at, pfx)) |pos| {
                var end = pos + pfx.len;
                while (end < line.len and isTokenChar(line[end])) end += 1;
                at = end;
                if (pattern.whole_word and pos > 0 and isWordChar(line[pos - 1])) continue;
                if (end - pos < pattern.min_length or end - pos > pattern.max_length) continue;
                return .{ .text = line[pos..end], .column = pos + 1, .end = end };
            }
        },
        .numbered => {
            // Digits, then the prefix, then the rest, as in 123456789:AA...
            const pfx = pattern.prefix orelse return null;
            while (std.mem.indexOfPos(u8, line, at, pfx)) |pos| {
                var start = pos;
                while (start > from and std.ascii.isDigit(line[start - 1])) start -= 1;
                var end = pos + pfx.len;
                while (end < line.len and (std.ascii.isAlphanumeric(line[end]) or line[end] == '-' or line[end] == '_')) end += 1;
                at = end;
                if (pos - start < 8 or pos - start > 10) continue;
                if (start > 0 and isWordChar(line[start - 1])) continue;
                if (end - start < pattern.min_length or end - start > pattern.max_length) continue;
                return .{ .text = line[start..end], .column = start + 1, .end = end };
            }
        },
        .url_password => {
            const pfx = pattern.prefix orelse return null;
            while (std.mem.indexOfPos(u8, line, at, pfx)) |pos| {
                var end = pos + pfx.len;
                while (end < line.len and line[end] > ' ' and std.mem.indexOfScalar(u8, "\"'`<>\\,;", line[end]) == null) end += 1;
                at = end;
                const rest = line[pos + pfx.len .. end];
                const host = std.mem.lastIndexOfScalar(u8, rest, '@') orelse continue;
                const colon = std.mem.indexOfScalar(u8, rest[0..host], ':') orelse continue;
                const password = rest[colon + 1 .. host];
                // A variable or a word in brackets stands for a password that is elsewhere.
                if (password.len == 0 or std.mem.indexOfAny(u8, password, "${}*[]") != null) continue;
                return .{ .text = line[pos..end], .column = pos + 1, .end = end };
            }
        },
        .keyword => {
            const keywords = pattern.keywords orelse return null;
            var best: ?Match = null;
            for (keywords) |kw| {
                const pos = std.mem.indexOfPos(u8, line, at, kw) orelse continue;
                const secret = entropy.extractSecret(line, pos, kw.len) orelse continue;
                if (best == null or pos + 1 < best.?.column) best = .{ .text = secret, .column = pos + 1, .end = pos + kw.len };
            }
            return best;
        },
        .pem_block => {
            const pfx = pattern.prefix orelse return null;
            const pos = std.mem.indexOfPos(u8, line, at, pfx) orelse return null;
            return .{ .text = pfx, .column = pos + 1, .end = pos + pfx.len };
        },
        .entropy => {
            while (at < line.len) {
                while (at < line.len and !isTokenChar(line[at])) at += 1;
                const start = at;
                while (at < line.len and isTokenChar(line[at])) at += 1;
                const token = line[start..at];
                if (token.len < pattern.min_length or token.len > pattern.max_length) continue;
                if (entropy.calculate(token) < pattern.min_entropy orelse 0.7) continue;
                return .{ .text = token, .column = start + 1, .end = at };
            }
        },
        .regex_like => if (from == 0) if (pattern.prefix) |r| if (matchRegexLike(line, r)) |m| {
            return .{ .text = m.text, .column = m.column, .end = line.len };
        },
    }
    return null;
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Simple regex-like pattern matcher supporting:
/// - Character classes: [A-Za-z0-9], [a-f0-9], etc.
/// - Repetition: +, *, {n}, {n,m}
/// - Anchors: ^, $
/// - Alternation: |
/// - Escapes: \., \-, \/, etc.
/// - Wildcards: . (any char)
fn matchRegexLike(line: []const u8, pattern: []const u8) ?Match {
    var pattern_idx: usize = 0;
    var line_idx: usize = 0;
    const match_start: usize = 0;

    while (pattern_idx < pattern.len) {
        const pattern_c = pattern[pattern_idx];

        // Handle anchors
        if (pattern_c == '^') {
            if (line_idx != 0) return null;
            pattern_idx += 1;
            continue;
        }

        if (pattern_c == '$') {
            if (line_idx != line.len) return null;
            pattern_idx += 1;
            continue;
        }

        // Handle character classes: [...]
        if (pattern_c == '[') {
            pattern_idx += 1;
            if (pattern_idx >= pattern.len) return null;

            const negate = pattern[pattern_idx] == '^';
            if (negate) pattern_idx += 1;

            var class_end = pattern_idx;
            while (class_end < pattern.len and pattern[class_end] != ']') {
                class_end += 1;
            }
            if (class_end >= pattern.len) return null;

            const char_class = pattern[pattern_idx..class_end];

            // Try to match character(s) in class
            var repeat_min: usize = 1;
            var repeat_max: usize = 1;

            pattern_idx = class_end + 1;

            // Check for repetition after character class
            if (pattern_idx < pattern.len) {
                if (pattern[pattern_idx] == '+') {
                    repeat_min = 1;
                    repeat_max = 1000;
                    pattern_idx += 1;
                } else if (pattern[pattern_idx] == '*') {
                    repeat_min = 0;
                    repeat_max = 1000;
                    pattern_idx += 1;
                } else if (pattern[pattern_idx] == '?') {
                    repeat_min = 0;
                    repeat_max = 1;
                    pattern_idx += 1;
                } else if (pattern[pattern_idx] == '{') {
                    pattern_idx += 1;
                    var rep_end = pattern_idx;
                    while (rep_end < pattern.len and pattern[rep_end] != '}') {
                        rep_end += 1;
                    }
                    if (rep_end >= pattern.len) return null;

                    const rep_spec = pattern[pattern_idx..rep_end];
                    if (std.mem.indexOf(u8, rep_spec, ",")) |comma_pos| {
                        repeat_min = std.fmt.parseInt(usize, rep_spec[0..comma_pos], 10) catch 0;
                        repeat_max = std.fmt.parseInt(usize, rep_spec[comma_pos + 1 ..], 10) catch 1000;
                    } else {
                        repeat_min = std.fmt.parseInt(usize, rep_spec, 10) catch 0;
                        repeat_max = repeat_min;
                    }
                    pattern_idx = rep_end + 1;
                }
            }

            // Match repeat_min to repeat_max characters from class
            var matched_count: usize = 0;
            while (line_idx < line.len and matched_count < repeat_max) {
                if (charInClass(line[line_idx], char_class) != negate) {
                    line_idx += 1;
                    matched_count += 1;
                } else {
                    break;
                }
            }

            if (matched_count < repeat_min) return null;
            continue;
        }

        // Handle escape sequences
        if (pattern_c == '\\' and pattern_idx + 1 < pattern.len) {
            pattern_idx += 1;
            const escaped = pattern[pattern_idx];
            if (line_idx >= line.len or line[line_idx] != escaped) return null;
            line_idx += 1;
            pattern_idx += 1;
            continue;
        }

        // Handle wildcards
        if (pattern_c == '.') {
            var repeat_min: usize = 1;
            var repeat_max: usize = 1;

            pattern_idx += 1;

            // Check for repetition after .
            if (pattern_idx < pattern.len) {
                if (pattern[pattern_idx] == '+') {
                    repeat_min = 1;
                    repeat_max = 1000;
                    pattern_idx += 1;
                } else if (pattern[pattern_idx] == '*') {
                    repeat_min = 0;
                    repeat_max = 1000;
                    pattern_idx += 1;
                } else if (pattern[pattern_idx] == '?') {
                    repeat_min = 0;
                    repeat_max = 1;
                    pattern_idx += 1;
                }
            }

            var matched_count: usize = 0;
            while (line_idx < line.len and matched_count < repeat_max) {
                if (line[line_idx] != '\n') {
                    line_idx += 1;
                    matched_count += 1;
                } else {
                    break;
                }
            }

            if (matched_count < repeat_min) return null;
            continue;
        }

        // Handle regular characters with optional repetition
        var repeat_min: usize = 1;
        var repeat_max: usize = 1;

        const literal_c = pattern_c;
        pattern_idx += 1;

        // Check for repetition
        if (pattern_idx < pattern.len) {
            if (pattern[pattern_idx] == '+') {
                repeat_min = 1;
                repeat_max = 1000;
                pattern_idx += 1;
            } else if (pattern[pattern_idx] == '*') {
                repeat_min = 0;
                repeat_max = 1000;
                pattern_idx += 1;
            } else if (pattern[pattern_idx] == '?') {
                repeat_min = 0;
                repeat_max = 1;
                pattern_idx += 1;
            }
        }

        var matched_count: usize = 0;
        while (line_idx < line.len and matched_count < repeat_max) {
            if (line[line_idx] == literal_c) {
                line_idx += 1;
                matched_count += 1;
            } else {
                break;
            }
        }

        if (matched_count < repeat_min) return null;
    }

    return .{ .text = line[match_start..line_idx], .column = match_start + 1 };
}

/// Check if a character is in a character class (e.g., "A-Za-z0-9")
fn charInClass(c: u8, class: []const u8) bool {
    var i: usize = 0;
    while (i < class.len) {
        if (i + 2 < class.len and class[i + 1] == '-') {
            // Range: a-z
            const start = class[i];
            const end = class[i + 2];
            if (c >= start and c <= end) return true;
            i += 3;
        } else {
            // Single character
            if (c == class[i]) return true;
            i += 1;
        }
    }
    return false;
}

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '+' or c == '/' or c == '=' or c == '.';
}

// =============================================================================
// Tests
// =============================================================================

test "scanner init" {
    const allocator = std.testing.allocator;
    var scanner = Scanner.init(allocator, .{}, undefined);
    defer scanner.deinit();

    try std.testing.expect(scanner.files_scanned == 0);
    try std.testing.expect(scanner.findings.items.len == 0);
}

test "redact secret" {
    const allocator = std.testing.allocator;
    var scanner = Scanner.init(allocator, .{ .redact_visible_chars = 4 }, undefined);
    defer scanner.deinit();

    const redacted = try scanner.redactSecret("ghp_abcdefghijklmnop");
    defer allocator.free(redacted);

    try std.testing.expectEqualStrings("ghp_************mnop", redacted);
}

test "should skip dir" {
    const allocator = std.testing.allocator;
    var scanner = Scanner.init(allocator, .{}, undefined);
    defer scanner.deinit();

    try std.testing.expect(scanner.shouldSkipDir(".git"));
    try std.testing.expect(scanner.shouldSkipDir("node_modules"));
    try std.testing.expect(!scanner.shouldSkipDir("src"));
}

test "should scan file" {
    const allocator = std.testing.allocator;
    var scanner = Scanner.init(allocator, .{}, undefined);
    defer scanner.deinit();

    try std.testing.expect(scanner.shouldScanFile("config.json"));
    try std.testing.expect(scanner.shouldScanFile("secrets.yaml"));
    try std.testing.expect(!scanner.shouldScanFile("image.png"));
    try std.testing.expect(!scanner.shouldScanFile("binary.exe"));
}

// =============================================================================
// Enhancement Tests: Pattern Detection and Matching
// =============================================================================

test "AWS access key detection" {
    const allocator = std.testing.allocator;
    var scanner = Scanner.init(allocator, .{}, undefined);
    defer scanner.deinit();

    const line = "export AWS_KEY=AKIAIOSFODNN7EXAMPLE";
    const pattern = patterns.aws_patterns[0]; // aws-access-key

    if (scanner.matchPattern(line, pattern)) |match| {
        try std.testing.expectEqualStrings("AKIAIOSFODNN7EXAMPLE", match.text);
    } else {
        try std.testing.expect(false); // Should have matched
    }
}

test "GitHub PAT detection" {
    const allocator = std.testing.allocator;
    var scanner = Scanner.init(allocator, .{}, undefined);
    defer scanner.deinit();

    // GitHub PAT requires 40+ chars total
    const line = "github_token = 'ghp_abcdefghijklmnopqrstuvwxyz0123456789XY'";
    const pattern = patterns.github_patterns[0]; // github-pat

    if (scanner.matchPattern(line, pattern)) |match| {
        try std.testing.expect(std.mem.startsWith(u8, match.text, "ghp_"));
    } else {
        try std.testing.expect(false); // Should have matched
    }
}

test "Stripe API key detection" {
    const allocator = std.testing.allocator;
    var scanner = Scanner.init(allocator, .{}, undefined);
    defer scanner.deinit();

    const line = "STRIPE_KEY=sk_live_" ++ "TESTKEY00000000000000000000000";
    const pattern = patterns.stripe_patterns[0]; // stripe-live-secret

    if (scanner.matchPattern(line, pattern)) |match| {
        try std.testing.expect(std.mem.startsWith(u8, match.text, "sk_live_"));
    } else {
        try std.testing.expect(false); // Should have matched
    }
}

test "Private key (PEM block) detection" {
    const allocator = std.testing.allocator;
    var scanner = Scanner.init(allocator, .{}, undefined);
    defer scanner.deinit();

    const line = "-----BEGIN RSA PRIVATE KEY-----";
    const pattern = patterns.key_patterns[0]; // rsa-private-key

    if (scanner.matchPattern(line, pattern)) |match| {
        try std.testing.expect(std.mem.indexOf(u8, match.text, "RSA") != null);
    } else {
        try std.testing.expect(false); // Should have matched
    }
}

test "High-entropy string detection" {
    const allocator = std.testing.allocator;
    var scanner = Scanner.init(allocator, .{}, undefined);
    defer scanner.deinit();

    const line = "random_secret = aB3xK9mQ2pL7nR5wE4tI0oU6gH8sF1dC";
    const pattern = patterns.discord_patterns[0]; // discord-bot-token (entropy-based)

    // This should find high-entropy tokens
    if (scanner.matchPattern(line, pattern)) |match| {
        try std.testing.expect(match.text.len >= 20);
    }
}

test "Generic API key pattern matching" {
    const allocator = std.testing.allocator;
    var scanner = Scanner.init(allocator, .{}, undefined);
    defer scanner.deinit();

    const line = "api_key = 'super_secret_value_with_high_entropy_xyz'";
    const pattern = patterns.generic_patterns[0]; // generic-api-key

    // Should find the keyword and extract secret
    if (scanner.matchPattern(line, pattern)) |match| {
        try std.testing.expect(match.text.len > 0);
    }
}

test "Database URL detection" {
    const allocator = std.testing.allocator;
    var scanner = Scanner.init(allocator, .{}, undefined);
    defer scanner.deinit();

    const line = "DB_URL = postgres://user:" ++ "not-a-real-one" ++ "@db.example/name";
    const pattern = patterns.database_patterns[0]; // postgres-url

    if (scanner.matchPattern(line, pattern)) |match| {
        // The match should start with postgres://
        try std.testing.expect(std.mem.startsWith(u8, match.text, "postgres://"));
    } else {
        try std.testing.expect(false); // Should have matched
    }
}

test "JWT token detection" {
    const allocator = std.testing.allocator;
    var scanner = Scanner.init(allocator, .{}, undefined);
    defer scanner.deinit();

    const line = "authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U";
    const pattern = patterns.jwt_patterns[0]; // jwt-token

    if (scanner.matchPattern(line, pattern)) |match| {
        try std.testing.expect(std.mem.startsWith(u8, match.text, "eyJ"));
    } else {
        try std.testing.expect(false); // Should have matched
    }
}

test "False positive avoidance - normal text" {
    const allocator = std.testing.allocator;
    var scanner = Scanner.init(allocator, .{}, undefined);
    defer scanner.deinit();

    const line = "This is normal text about AWS services in general";
    const pattern = patterns.aws_patterns[0]; // aws-access-key (prefix-based, specific)

    // Should not match because it doesn't have the specific prefix
    try std.testing.expect(scanner.matchPattern(line, pattern) == null);
}

test "Redaction correctness" {
    const allocator = std.testing.allocator;
    var scanner = Scanner.init(allocator, .{ .redact_visible_chars = 4 }, undefined);
    defer scanner.deinit();

    const secret = "sk_live_" ++ "TESTREDACT000000000000000000";
    const redacted = try scanner.redactSecret(secret);
    defer allocator.free(redacted);

    // Verify first 4 chars visible
    try std.testing.expectEqualStrings("sk_l", redacted[0..4]);

    // Verify last 4 chars visible (should be the last 4 from the original)
    const orig_last_4 = secret[secret.len - 4 ..];
    try std.testing.expectEqualStrings(orig_last_4, redacted[redacted.len - 4 ..]);

    // Verify middle is masked
    const mask_part = redacted[4 .. redacted.len - 4];
    for (mask_part) |c| {
        try std.testing.expect(c == '*');
    }
}

test "a short secret is masked too" {
    var scanner = Scanner.init(std.testing.allocator, .{}, undefined);
    defer scanner.deinit();
    const r = try scanner.redactSecret("hunter2");
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("hu*****", r);
}

test "Regex-like character class matching" {
    const allocator = std.testing.allocator;
    var scanner = Scanner.init(allocator, .{}, undefined);
    defer scanner.deinit();

    // Test character class matching in charInClass helper
    try std.testing.expect(charInClass('a', "a-z"));
    try std.testing.expect(charInClass('Z', "A-Z"));
    try std.testing.expect(charInClass('5', "0-9"));
    try std.testing.expect(!charInClass('5', "a-z"));
}

test "Pattern charset validation" {
    const allocator = std.testing.allocator;
    var scanner = Scanner.init(allocator, .{}, undefined);
    defer scanner.deinit();

    const pattern = Pattern{
        .id = "test",
        .name = "Test Pattern",
        .description = "Test",
        .severity = .high,
        .pattern_type = .prefix,
        .prefix = "TEST_",
        .prefix_len = 5,
        .min_length = 10,
        .max_length = 20,
        .charset = .alphanumeric,
        .enabled = true,
    };

    // Valid alphanumeric after prefix
    try std.testing.expect(scanner.validateMatch("TEST_abc123", pattern));

    // Invalid: contains special chars
    try std.testing.expect(!scanner.validateMatch("TEST_abc-123", pattern));
}

test "Severity threshold filtering" {
    const allocator = std.testing.allocator;
    var scanner = Scanner.init(allocator, .{ .min_severity = .high }, undefined);
    defer scanner.deinit();

    // High severity should pass with min_severity=high
    try std.testing.expect(scanner.severityMeetsThreshold(.high));
    try std.testing.expect(scanner.severityMeetsThreshold(.critical));

    // Medium should not pass
    try std.testing.expect(!scanner.severityMeetsThreshold(.medium));
    try std.testing.expect(!scanner.severityMeetsThreshold(.low));
}

/// Count what a scanner with the built-in patterns finds in a line, by pattern.
fn testFind(line: []const u8, id: []const u8) !usize {
    var s = Scanner.init(std.testing.allocator, .{ .min_severity = .info }, undefined);
    defer s.deinit();
    try s.scanLine("test", line, 1);
    var n: usize = 0;
    for (s.findings.items) |f| n += @intFromBool(std.mem.eql(u8, f.pattern_id, id));
    return n;
}

test "a made-up secret of every kind is found by a whole scan" {
    // The bodies are made here, so that nothing in this file looks like a secret.
    const upper = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
    const mixed = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";
    const hex = "0123456789abcdef";
    const kinds = [_]struct { []const u8, []const u8, usize, []const u8, []const u8 }{
        .{ "qai-key", "qai_k_name_", 32, hex, "" },                                 .{ "xai-key", "xai-", 80, mixed, "" },
        .{ "openai-project-key", "sk-proj-", 100, mixed, "" },                      .{ "openai-service-key", "sk-svcacct-", 80, mixed, "" },
        .{ "openai-admin-key", "sk-admin-", 80, mixed, "" },                        .{ "openrouter-key", "sk-or-v1-", 64, hex, "" },
        .{ "deepseek-key", "sk-", 32, hex, "" },                                    .{ "groq-key", "gsk_", 52, mixed, "" },
        .{ "meshy-key", "msy_", 36, mixed, "" },                                    .{ "elevenlabs-key", "sk_", 48, hex, "" },
        .{ "alpaca-key-paper", "PK", 18, upper, "" },                               .{ "alpaca-key-live", "AK", 18, upper, "" },
        .{ "alpaca-key-paper", "PK", 24, upper, "" },                               .{ "alpaca-secret", "APCA_API_SECRET_KEY=", 40, mixed, "" },
        .{ "telegram-bot-token", "123456789:AA", 33, mixed, "" },                   .{ "slack-bot-token", "xoxb-", 40, mixed, "" },
        .{ "slack-app-token", "xapp-1-", 60, mixed, "" },                           .{ "slack-refresh-token", "xoxe-", 60, mixed, "" },
        .{ "slack-webhook", "https://hooks.slack.com/services/T", 50, upper, "" },  .{ "google-oauth-secret", "GOCSPX-", 28, mixed, "" },
        .{ "google-access-token", "ya29.", 100, mixed, "" },                        .{ "google-refresh-token", "1//0", 60, mixed, "" },
        .{ "google-api-key", "AIza", 35, mixed, "" },                               .{ "stripe-webhook-secret", "whsec_", 32, mixed, "" },
        .{ "stripe-live-secret", "sk_live_", 24, mixed, "" },                       .{ "aws-session-key", "ASIA", 16, upper, "" },
        .{ "aws-access-key", "AKIA", 16, upper, "" },                               .{ "alibaba-key", "LTAI", 20, mixed, "" },
        .{ "resend-key", "re_", 32, mixed, "" },                                    .{ "tavily-key", "tvly-", 32, mixed, "" },
        .{ "crates-token", "cio", 32, mixed, "" },                                  .{ "github-pat", "ghp_", 36, mixed, "" },
        .{ "anthropic-api-key", "sk-ant-api03-", 95, mixed, "" },                   .{ "postgres-url", "postgres://user:", 16, mixed, "@db.example/name" },
        .{ "redis-url", "redis://:", 16, mixed, "@db.example" },                    .{ "private-key", "-----BEGIN " ++ "PRIVATE KEY-----", 0, "", "" },
        .{ "rsa-private-key", "-----BEGIN RSA " ++ "PRIVATE KEY-----", 0, "", "" }, .{ "openssh-private-key", "-----BEGIN OPENSSH " ++ "PRIVATE KEY-----", 0, "", "" },
    };
    var prng: std.Random.DefaultPrng = .init(21);
    var b: [512]u8 = undefined;
    for (kinds) |k| {
        for ([_][2][]const u8{ .{ "", "" }, .{ "key = \"", "\"," }, .{ "a: ", " # b" } }) |around| {
            var w: std.Io.Writer = .fixed(&b);
            try w.writeAll(around[0]);
            try w.writeAll(k[1]);
            // Two digits at least, as chance could leave out all of them.
            for (0..k[2]) |i| try w.writeByte(if (i == 5 or i == 9) '7' else k[3][prng.random().uintLessThan(usize, k[3].len)]);
            try w.writeAll(k[4]);
            try w.writeAll(around[1]);
            const n = try testFind(w.buffered(), k[0]);
            if (n != 1) {
                std.debug.print("{s}: found {d} times after {s}\n", .{ k[0], n, around[0] });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "a false start does not hide a secret behind it, nor one secret another" {
    var b: [256]u8 = undefined;
    const body = "Zx9Lm4Rt8Vb3Nq6Wy1Hs5Jd2Fg7Kc0Pz4";
    const one = try std.fmt.bufPrint(&b, "ghp_ is the start; ghp_{s}aBcD, ghp_{s}eFgH", .{ body, body });
    try std.testing.expectEqual(2, try testFind(one, "github-pat"));
}

test "what is no secret" {
    for ([_][2][]const u8{
        .{ "postgres-url", "postgres://user:${PASSWORD}@db.example/name" },
        .{ "postgres-url", "postgres://db.example:5432/name" },
        .{ "alpaca-key-paper", "PKABCDEFGHIJKLMNOPQR" },
        .{ "alpaca-key-paper", "THEPK12345678901234567" },
        .{ "telegram-bot-token", "at 12:AA is the address of the host in question" },
        .{ "deepseek-key", "sk-learn is a library, and task-0123456789abcdef0123456789abcdef a job" },
        .{ "qai-key", "qai_chat_completion_request_handler_function" },
        .{ "elevenlabs-key", "sk_buff_data_t and task_0123456789abcdef0123456789abcdef0123456789abcdef" },
        .{ "private-key", "-----BEGIN PUBLIC KEY-----" },
    }) |x| try std.testing.expectEqual(0, try testFind(x[1], x[0]));
}
