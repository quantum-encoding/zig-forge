//! secrets — Cross-platform encrypted secret manager
//!
//! AES-256-GCM encrypted vault. Key derivation:
//!   - v2 (current writes): Argon2id, t=3, m=64 MiB, p=1
//!   - v1 (legacy read-compat): PBKDF2-HMAC-SHA256, 600k rounds
//! New writes always produce v2; a v1 vault is transparently re-encrypted as
//! v2 on the next mutating command. Single static binary, zero runtime deps.
//!
//! Vault format (binary):
//!   [4]  magic: "QVLT"
//!   [1]  version: 0x01 (PBKDF2) | 0x02 (Argon2id)
//!   [16] KDF salt
//!   [12] AES-GCM nonce
//!   [16] AES-GCM auth tag
//!   [..] ciphertext (encrypted key-value pairs)
//!
//! Plaintext format: repeated [2 BE keylen][key][4 BE vallen][value], terminated [0x00 0x00]

const std = @import("std");
const builtin = @import("builtin");
const crypto = std.crypto;
const Aes256Gcm = crypto.aead.aes_gcm.Aes256Gcm;
const pbkdf2 = crypto.pwhash.pbkdf2;
const argon2 = crypto.pwhash.argon2;
const mem = std.mem;
const fs = std.fs;

// Zig 0.17 removed @cImport (C translation moved to an external package). Everything this CLI
// takes from libc is declared by std.c with the same prototypes on 0.16 and 0.17, so the
// namespace keeps the C spelling of the call sites; strlen is the one symbol std.c lacks.
const c = struct {
    pub const exit = std.c.exit;
    pub const write = std.c.write;
    pub const read = std.c.read;
    pub const malloc = std.c.malloc;
    pub const free = std.c.free;
    pub const getenv = std.c.getenv;
    pub const isatty = std.c.isatty;
    pub const close = std.c.close;
    pub const open = std.c.open;
    pub const mkdir = std.c.mkdir;
    pub const rename = std.c.rename;
    pub const unlink = std.c.unlink;
    pub const fsync = std.c.fsync;
    pub const flock = std.c.flock;
    pub const struct_termios = std.c.termios;
    pub const tcgetattr = std.c.tcgetattr;
    pub const tcsetattr = std.c.tcsetattr;
    pub extern "c" fn realpath(path: [*:0]const u8, resolved: ?[*]u8) ?[*:0]u8;
    pub extern "c" fn strlen(s: [*:0]const u8) usize;
};

/// Cross-platform secure random bytes. Fails closed: a short/failed read of the
/// kernel CSPRNG aborts the process rather than leaving the AES-GCM salt/nonce
/// as uninitialized stack memory (nonce reuse is catastrophic for an AEAD vault).
/// macOS: arc4random_buf (always available, kernel CSPRNG, cannot fail)
/// Linux: getrandom(2) with a fill loop that handles EINTR/short reads (kernel 3.17+)
fn secureRandom(buf: []u8) void {
    if (comptime builtin.os.tag.isDarwin()) {
        const arc4random = @extern(*const fn ([*]u8, usize) callconv(.c) void, .{ .name = "arc4random_buf" });
        arc4random(buf.ptr, buf.len);
    } else if (comptime builtin.os.tag == .linux) {
        // Linux: getrandom(2) syscall — blocking, CSPRNG, no fd needed.
        var remaining = buf;
        while (remaining.len > 0) {
            const result = std.os.linux.getrandom(remaining.ptr, remaining.len, 0);
            const signed: isize = @bitCast(result);
            if (signed < 0) {
                const errno: std.os.linux.E = @enumFromInt(@as(usize, @intCast(-signed)));
                if (errno == .INTR) continue; // interrupted, retry
                write_stderr("Error: kernel RNG (getrandom) failed\n");
                c.exit(1);
            }
            const n: usize = @intCast(signed);
            if (n == 0) {
                write_stderr("Error: kernel RNG returned no entropy\n");
                c.exit(1);
            }
            remaining = remaining[n..];
        }
    } else {
        @compileError("secureRandom: unsupported OS");
    }
}

// ── Constants ──

const MAGIC = [4]u8{ 'Q', 'V', 'L', 'T' };
const VERSION_PBKDF2: u8 = 0x01; // legacy vaults, read-only compat
const VERSION_ARGON2: u8 = 0x02; // current write format
const VERSION: u8 = VERSION_ARGON2; // what new writes emit
const SALT_LEN = 16;
const NONCE_LEN = 12;
const TAG_LEN = 16;
const HEADER_LEN = 4 + 1 + SALT_LEN + NONCE_LEN + TAG_LEN; // 49
const KEY_LEN = 32;
const MAX_VAULT_SIZE = 4 * 1024 * 1024; // 4 MiB
const MAX_KEY_LEN = 256;
const MAX_VALUE_LEN = 64 * 1024; // 64 KiB per value

// Argon2id parameters (v2 write path). m is in KiB; 65536 KiB = 64 MiB.
// p=1 keeps derivation single-threaded (no std.Io worker pool needed for a
// one-shot CLI unlock); t=3/64 MiB exceeds OWASP's Argon2id minimum.
const ARGON2_T: u32 = 3;
const ARGON2_M: u32 = 64 * 1024;
const ARGON2_P: u24 = 1;

// PBKDF2-HMAC-SHA256 rounds (v1 legacy read path only).
const PBKDF2_ROUNDS = 600_000; // OWASP 2023 recommendation for SHA-256

// ── I/O helpers (no std.io in Zig 0.16) ──

/// Output that is cut short must not pass for all of it.
fn write_stdout(msg: []const u8) void {
    if (!writeAll(1, msg)) fatal("Error: cannot write the output\n");
}

fn write_stderr(msg: []const u8) void {
    _ = writeAll(2, msg);
}

fn writeAll(fd: c_int, msg: []const u8) bool {
    var rest = msg;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n < 0 and std.c.errno(n) == .INTR) continue;
        if (n <= 0) return false;
        rest = rest[@intCast(n)..];
    }
    return true;
}

fn fatal(msg: []const u8) noreturn {
    write_stderr(msg);
    c.exit(1);
}

fn wipe(s: []u8) void {
    crypto.secureZero(u8, s);
}

fn print_stderr(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch return;
    write_stderr(msg);
}

fn print_stdout(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch return;
    write_stdout(msg);
}

/// One line of `fd` without its end, or null if there is nothing more.
fn readLine(fd: c_int, buf: []u8) error{TooLong}!?[]u8 {
    var pos: usize = 0;
    while (true) {
        var byte: [1]u8 = undefined;
        const n = c.read(fd, &byte, 1);
        if (n < 0 and std.c.errno(n) == .INTR) continue;
        if (n <= 0) return if (pos == 0) null else buf[0..pos];
        if (byte[0] == '\n') return buf[0..pos];
        if (pos == buf.len) return error.TooLong;
        buf[pos] = byte[0];
        pos += 1;
    }
}

// ── Types ──

const Entry = struct {
    key: []u8,
    value: []u8,
};

const Vault = struct {
    entries: [512]Entry = undefined,
    count: usize = 0,
    /// False if the file has entries that are not here. Saving would lose them.
    complete: bool = true,

    fn get(self: *const Vault, key: []const u8) ?[]const u8 {
        for (self.entries[0..self.count]) |entry| {
            if (mem.eql(u8, entry.key, key)) return entry.value;
        }
        return null;
    }

    /// Returns true if stored, false if rejected (oversize key/value or vault full).
    /// Enforcing the limits here (not only on deserialize) is what keeps `serialize`
    /// from ever overflowing `work_buf` and prevents a >MAX_VALUE_LEN entry from being
    /// written and then silently dropped on the next load.
    fn set(self: *Vault, key: []const u8, value: []const u8) bool {
        if (key.len == 0 or key.len > MAX_KEY_LEN) {
            write_stderr("Error: key length out of range\n");
            return false;
        }
        if (value.len > MAX_VALUE_LEN) {
            write_stderr("Error: value exceeds 64 KiB limit\n");
            return false;
        }
        // Update existing
        for (self.entries[0..self.count]) |*entry| {
            if (mem.eql(u8, entry.key, key)) {
                wipe(entry.value);
                freeSlice(entry.value); // free old allocation before overwriting the pointer
                allocCopy(&entry.value, value);
                return true;
            }
        }
        // Add new
        if (self.count >= 512) {
            write_stderr("Error: vault full (max 512 entries)\n");
            return false;
        }
        allocCopy(&self.entries[self.count].key, key);
        allocCopy(&self.entries[self.count].value, value);
        self.count += 1;
        return true;
    }

    fn delete(self: *Vault, key: []const u8) bool {
        for (self.entries[0..self.count], 0..) |*entry, i| {
            if (mem.eql(u8, entry.key, key)) {
                freeSlice(entry.key);
                wipe(entry.value);
                freeSlice(entry.value);
                // Shift remaining
                var j = i;
                while (j + 1 < self.count) : (j += 1) {
                    self.entries[j] = self.entries[j + 1];
                }
                self.count -= 1;
                return true;
            }
        }
        return false;
    }

    /// Serialize into `buf`. Returns null (rather than overflowing `buf`) if the
    /// entries plus the 2-byte terminator don't fit — 512 entries × ~64 KiB values
    /// can exceed the 4 MiB work buffer even though each entry is individually capped.
    fn serialize(self: *const Vault, buf: []u8) ?usize {
        // Without the entries that were not read, it would replace them.
        if (!self.complete) return null;
        var pos: usize = 0;
        for (self.entries[0..self.count]) |entry| {
            // Need: 2 (klen) + key + 4 (vlen) + value, and later 2 for the terminator.
            const need = 2 + entry.key.len + 4 + entry.value.len;
            if (pos + need + 2 > buf.len) return null;
            // Key: [2 BE len][bytes]
            buf[pos] = @intCast(entry.key.len >> 8);
            buf[pos + 1] = @intCast(entry.key.len & 0xFF);
            pos += 2;
            @memcpy(buf[pos .. pos + entry.key.len], entry.key);
            pos += entry.key.len;
            // Value: [4 BE len][bytes]
            const vlen = entry.value.len;
            buf[pos] = @intCast((vlen >> 24) & 0xFF);
            buf[pos + 1] = @intCast((vlen >> 16) & 0xFF);
            buf[pos + 2] = @intCast((vlen >> 8) & 0xFF);
            buf[pos + 3] = @intCast(vlen & 0xFF);
            pos += 4;
            @memcpy(buf[pos .. pos + vlen], entry.value);
            pos += vlen;
        }
        if (pos + 2 > buf.len) return null;
        buf[pos] = 0;
        buf[pos + 1] = 0;
        return pos + 2;
    }

    fn deserialize(data: []const u8) Vault {
        var vault = Vault{ .complete = false };
        var pos: usize = 0;
        while (pos + 2 <= data.len) {
            const klen: usize = mem.readInt(u16, data[pos..][0..2], .big);
            pos += 2;
            if (klen == 0) {
                vault.complete = pos == data.len;
                break;
            }
            if (vault.count == vault.entries.len or klen > MAX_KEY_LEN or klen > data.len - pos) break;
            const key = data[pos..][0..klen];
            pos += klen;
            if (data.len - pos < 4) break;
            const vlen: usize = mem.readInt(u32, data[pos..][0..4], .big);
            pos += 4;
            if (vlen > MAX_VALUE_LEN or vlen > data.len - pos) break;
            allocCopy(&vault.entries[vault.count].key, key);
            allocCopy(&vault.entries[vault.count].value, data[pos..][0..vlen]);
            pos += vlen;
            vault.count += 1;
        }
        return vault;
    }

    fn deinit(self: *Vault) void {
        for (self.entries[0..self.count]) |*entry| {
            freeSlice(entry.key);
            wipe(entry.value);
            freeSlice(entry.value);
        }
        self.count = 0;
    }
};

// ── Allocation via libc ──

fn allocCopy(dst: *[]u8, src: []const u8) void {
    const ptr = c.malloc(@max(src.len, 1)) orelse {
        write_stderr("Error: out of memory\n");
        c.exit(1);
    };
    const slice: [*]u8 = @ptrCast(ptr);
    @memcpy(slice[0..src.len], src);
    dst.* = slice[0..src.len];
}

fn freeSlice(s: []u8) void {
    c.free(s.ptr);
}

// ── Crypto ──

/// v2 KDF: Argon2id (t=3, m=64 MiB, p=1). Fatal on failure.
fn deriveKeyArgon2(passphrase: []const u8, salt: *const [SALT_LEN]u8) [KEY_LEN]u8 {
    var dk: [KEY_LEN]u8 = undefined;
    // p=1 → argon2 takes the single-threaded sync path and never touches `io`,
    // so a statically-initialized single-threaded Io is sufficient here.
    var threaded = std.Io.Threaded.init_single_threaded;
    argon2.kdf(
        std.heap.c_allocator,
        &dk,
        passphrase,
        salt,
        .{ .t = ARGON2_T, .m = ARGON2_M, .p = ARGON2_P },
        .argon2id,
        threaded.io(),
    ) catch {
        write_stderr("Error: key derivation failed\n");
        c.exit(1);
    };
    return dk;
}

/// v1 KDF: PBKDF2-HMAC-SHA256, 600k rounds. Legacy read path only. Fatal on failure.
fn deriveKeyPbkdf2(passphrase: []const u8, salt: *const [SALT_LEN]u8) [KEY_LEN]u8 {
    var dk: [KEY_LEN]u8 = undefined;
    pbkdf2(&dk, passphrase, salt, PBKDF2_ROUNDS, crypto.auth.hmac.sha2.HmacSha256) catch {
        write_stderr("Error: key derivation failed\n");
        c.exit(1);
    };
    return dk;
}

fn encryptVault(plaintext: []const u8, passphrase: []const u8, out: []u8) usize {
    var salt: [SALT_LEN]u8 = undefined;
    secureRandom(&salt);
    var nonce: [NONCE_LEN]u8 = undefined;
    secureRandom(&nonce);

    var key = deriveKeyArgon2(passphrase, &salt);
    defer wipe(&key);

    const ct = out[HEADER_LEN .. HEADER_LEN + plaintext.len];
    var tag: [TAG_LEN]u8 = undefined;
    Aes256Gcm.encrypt(ct, &tag, plaintext, "", nonce, key);

    @memcpy(out[0..4], &MAGIC);
    out[4] = VERSION;
    @memcpy(out[5 .. 5 + SALT_LEN], &salt);
    @memcpy(out[5 + SALT_LEN .. 5 + SALT_LEN + NONCE_LEN], &nonce);
    @memcpy(out[5 + SALT_LEN + NONCE_LEN .. HEADER_LEN], &tag);

    return HEADER_LEN + plaintext.len;
}

fn decryptVault(data: []const u8, passphrase: []const u8, out: []u8) ?usize {
    if (data.len < HEADER_LEN) return null;
    if (!mem.eql(u8, data[0..4], &MAGIC)) return null;
    const version = data[4];
    if (version != VERSION_ARGON2 and version != VERSION_PBKDF2) return null;

    const salt: *const [SALT_LEN]u8 = data[5 .. 5 + SALT_LEN];
    const nonce: *const [NONCE_LEN]u8 = data[5 + SALT_LEN ..][0..NONCE_LEN];
    const tag: *const [TAG_LEN]u8 = data[5 + SALT_LEN + NONCE_LEN ..][0..TAG_LEN];
    const ct = data[HEADER_LEN..];
    if (ct.len > out.len) return null;

    // Dispatch KDF on the stored version so legacy v1 (PBKDF2) vaults still open;
    // saveVault re-encrypts as v2 (Argon2id) on the next mutating command.
    var key = if (version == VERSION_ARGON2)
        deriveKeyArgon2(passphrase, salt)
    else
        deriveKeyPbkdf2(passphrase, salt);
    defer wipe(&key);

    Aes256Gcm.decrypt(out[0..ct.len], ct, tag.*, "", nonce.*, key) catch return null;
    return ct.len;
}

// ── File I/O ──

var vault_path_buf: [std.c.PATH_MAX]u8 = undefined;

fn getVaultPath() [:0]const u8 {
    const path = blk: {
        if (c.getenv("SECRETS_DIR")) |dir| if (dir[0] != 0) break :blk joined(&vault_path_buf, &.{ cstr(dir), "/vault.qvlt" });
        if (c.getenv("HOME")) |home| break :blk joined(&vault_path_buf, &.{ cstr(home), "/.config/secrets/vault.qvlt" });
        fatal("Error: HOME not set\n");
    };
    // A link stays, and the file it leads to is replaced.
    const real = c.realpath(path.ptr, null) orelse return path;
    defer c.free(real);
    return joined(&vault_path_buf, &.{cstr(real)});
}

fn joined(buf: []u8, parts: []const []const u8) [:0]const u8 {
    var n: usize = 0;
    for (parts) |part| {
        if (part.len >= buf.len - n) fatal("Error: path too long\n");
        @memcpy(buf[n..][0..part.len], part);
        n += part.len;
    }
    buf[n] = 0;
    return buf[0..n :0];
}

fn dirOf(buf: []u8, path: []const u8) [:0]const u8 {
    const at = mem.lastIndexOfScalar(u8, path, '/') orelse return ".";
    return joined(buf, &.{path[0..@max(at, 1)]});
}

/// Held until the process ends, so that of two changes at a time neither is lost.
fn lockVault(path: []const u8) void {
    var buf: [std.c.PATH_MAX]u8 = undefined;
    _ = c.mkdir(dirOf(&buf, path).ptr, 0o700);
    const fd = c.open(joined(&buf, &.{ path, ".lock" }).ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, @as(c_uint, 0o600));
    if (fd < 0) fatal("Error: cannot make the lock file of the vault\n");
    while (true) {
        const rc = c.flock(fd, std.c.LOCK.EX);
        if (rc == 0) return;
        if (std.c.errno(rc) != .INTR) fatal("Error: cannot lock the vault\n");
    }
}

// One more than a vault can have, to tell a file that is too large.
var file_buf: [MAX_VAULT_SIZE + HEADER_LEN + 1]u8 = undefined;

/// Null only if there is no such file. To take another error for that would replace the vault
/// by an empty one.
fn readFile(path: [:0]const u8) ?[]u8 {
    const fd = c.open(path.ptr, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
    if (fd < 0) {
        if (std.c.errno(fd) == .NOENT) return null;
        fatal("Error: cannot open the vault\n");
    }
    defer _ = c.close(fd);

    var total: usize = 0;
    while (total < file_buf.len) {
        const n = c.read(fd, file_buf[total..].ptr, file_buf.len - total);
        if (n < 0 and std.c.errno(n) == .INTR) continue;
        if (n < 0) fatal("Error: cannot read the vault\n");
        if (n == 0) return file_buf[0..total];
        total += @intCast(n);
    }
    fatal("Error: vault too large\n");
}

/// The old file stays until the new one is whole and on the disk.
fn writeFile(path: [:0]const u8, data: []const u8) bool {
    var suffix: [8]u8 = undefined;
    secureRandom(&suffix);
    var buf: [std.c.PATH_MAX]u8 = undefined;
    const temporary = joined(&buf, &.{ path, ".", &std.fmt.bytesToHex(suffix, .lower) });
    const fd = c.open(temporary.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(c_uint, 0o600));
    if (fd < 0) return false;
    const written = writeAll(fd, data) and c.fsync(fd) == 0;
    if (c.close(fd) != 0 or !written or c.rename(temporary.ptr, path.ptr) != 0) {
        _ = c.unlink(temporary.ptr);
        return false;
    }
    var dir_buf: [std.c.PATH_MAX]u8 = undefined;
    const dir = c.open(dirOf(&dir_buf, path).ptr, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
    if (dir >= 0) {
        _ = c.fsync(dir);
        _ = c.close(dir);
    }
    return true;
}

// ── Passphrase ──

var pp_buf: [1024]u8 = undefined;

/// `input` is what the command itself reads from standard input. A passphrase does not come from
/// there then, or the first of the secrets would be taken for it.
fn getPassphrase(input: enum { unused, secrets }) []const u8 {
    if (c.getenv("SECRETS_PASSPHRASE")) |pp| if (pp[0] != 0) return cstr(pp);

    var fd: c_int = 0;
    if (input == .secrets and c.isatty(0) == 0) {
        fd = c.open("/dev/tty", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, @as(c_uint, 0));
        if (fd < 0) fatal("Error: no terminal to ask for the passphrase, set SECRETS_PASSPHRASE\n");
    }
    defer if (fd != 0) {
        _ = c.close(fd);
    };
    write_stderr("Vault passphrase: ");
    const passphrase = (readHidden(fd, &pp_buf) catch fatal("Error: passphrase too long\n")) orelse "";
    if (passphrase.len == 0) fatal("Error: no passphrase\n");
    return passphrase;
}

/// A line, without echo if `fd` is a terminal.
fn readHidden(fd: c_int, buf: []u8) error{TooLong}!?[]u8 {
    var old: c.struct_termios = undefined;
    const quiet = c.tcgetattr(fd, &old) == 0;
    if (quiet) {
        var new = old;
        new.lflag.ECHO = false;
        _ = c.tcsetattr(fd, .NOW, &new);
    }
    defer if (quiet) {
        _ = c.tcsetattr(fd, .NOW, &old);
        write_stderr("\n");
    };
    return readLine(fd, buf);
}

// ── Commands ──

var work_buf: [MAX_VAULT_SIZE]u8 = undefined;
var encrypt_buf: [MAX_VAULT_SIZE + HEADER_LEN]u8 = undefined;

fn loadVault(passphrase: []const u8, path: [:0]const u8) Vault {
    const data = readFile(path) orelse return Vault{};

    const pt_len = decryptVault(data, passphrase, &work_buf) orelse {
        write_stderr("Error: wrong passphrase\n");
        c.exit(1);
    };
    defer wipe(work_buf[0..pt_len]);

    const vault = Vault.deserialize(work_buf[0..pt_len]);
    if (!vault.complete) write_stderr("Warning: the vault has entries that cannot be read\n");
    return vault;
}

fn saveVault(vault: *const Vault, passphrase: []const u8, path: [:0]const u8) void {
    const pt_len = vault.serialize(&work_buf) orelse fatal(if (vault.complete)
        "Error: vault too large to serialize\n"
    else
        "Error: not saved, as those entries would be lost\n");
    const enc_len = encryptVault(work_buf[0..pt_len], passphrase, &encrypt_buf);

    wipe(work_buf[0..pt_len]);

    if (!writeFile(path, encrypt_buf[0..enc_len])) {
        write_stderr("Error: failed to write vault\n");
        c.exit(1);
    }
}

fn cmdSet(args: []const [*:0]const u8) void {
    if (args.len < 1) {
        write_stderr("Usage: secrets set KEY [VALUE]\n");
        c.exit(1);
    }
    const key = cstr(args[0]);

    // Validate key
    for (key) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_') {
            print_stderr("Invalid key: use A-Z, 0-9, _\n", .{});
            c.exit(1);
        }
    }

    var value_buf: [MAX_VALUE_LEN]u8 = undefined;
    defer wipe(&value_buf);
    const value: []const u8 = if (args.len >= 2) cstr(args[1]) else line: {
        if (c.isatty(0) != 0) print_stderr("Enter value for {s}: ", .{key});
        const v = (readHidden(0, &value_buf) catch fatal("Error: value exceeds 64 KiB limit\n")) orelse "";
        if (v.len == 0) fatal("Error: empty value\n");
        break :line v;
    };

    const path = getVaultPath();
    const passphrase = getPassphrase(if (args.len >= 2) .unused else .secrets);

    lockVault(path);
    var vault = loadVault(passphrase, path);
    defer vault.deinit();

    if (!vault.set(key, value)) c.exit(1);
    saveVault(&vault, passphrase, path);

    print_stderr("Stored: {s}\n", .{key});
}

fn cmdGet(args: []const [*:0]const u8) void {
    if (args.len < 1) {
        write_stderr("Usage: secrets get KEY\n");
        c.exit(1);
    }
    const key = cstr(args[0]);
    const path = getVaultPath();
    const passphrase = getPassphrase(.unused);

    var vault = loadVault(passphrase, path);
    defer vault.deinit();

    if (vault.get(key)) |value| {
        write_stdout(value);
    } else {
        print_stderr("Not found: {s}\n", .{key});
        c.exit(1);
    }
}

fn cmdDelete(args: []const [*:0]const u8) void {
    if (args.len < 1) {
        write_stderr("Usage: secrets delete KEY\n");
        c.exit(1);
    }
    const key = cstr(args[0]);
    const path = getVaultPath();
    const passphrase = getPassphrase(.unused);

    lockVault(path);
    var vault = loadVault(passphrase, path);
    defer vault.deinit();

    if (vault.delete(key)) {
        saveVault(&vault, passphrase, path);
        print_stderr("Deleted: {s}\n", .{key});
    } else {
        print_stderr("Not found: {s}\n", .{key});
        c.exit(1);
    }
}

fn cmdList() void {
    const path = getVaultPath();
    const passphrase = getPassphrase(.unused);

    var vault = loadVault(passphrase, path);
    defer vault.deinit();

    for (vault.entries[0..vault.count]) |entry| {
        write_stdout(entry.key);
        write_stdout("\n");
    }
}

fn cmdEnv(json: bool) void {
    const path = getVaultPath();
    const passphrase = getPassphrase(.unused);

    var vault = loadVault(passphrase, path);
    defer vault.deinit();

    if (json) {
        write_stdout("{\n");
        for (vault.entries[0..vault.count], 0..) |entry, i| {
            write_stdout("  \"");
            write_stdout(entry.key);
            write_stdout("\": \"");
            writeJsonEscaped(entry.value);
            write_stdout("\"");
            if (i + 1 < vault.count) write_stdout(",");
            write_stdout("\n");
        }
        write_stdout("}\n");
    } else {
        for (vault.entries[0..vault.count]) |entry| {
            write_stdout("export ");
            write_stdout(entry.key);
            write_stdout("='");
            writeShellEscaped(entry.value);
            write_stdout("'\n");
        }
    }
}

fn cmdImport() void {
    const path = getVaultPath();
    const passphrase = getPassphrase(.secrets);

    lockVault(path);
    var vault = loadVault(passphrase, path);
    defer vault.deinit();

    var count: usize = 0;
    var skipped: usize = 0;
    // With room for `export`, spaces and quotes.
    var line_buf: [MAX_VALUE_LEN + MAX_KEY_LEN + 256]u8 = undefined;
    defer wipe(&line_buf);

    while (readLine(0, &line_buf) catch fatal("Error: line too long, nothing imported\n")) |line| {
        var trimmed = line;
        // Skip empty/comments
        while (trimmed.len > 0 and (trimmed[0] == ' ' or trimmed[0] == '\t')) trimmed = trimmed[1..];
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        // Strip "export "
        if (trimmed.len > 7 and mem.eql(u8, trimmed[0..7], "export ")) trimmed = trimmed[7..];

        // Find '='
        var eq: usize = 0;
        while (eq < trimmed.len and trimmed[eq] != '=') eq += 1;
        if (eq >= trimmed.len or eq == 0) {
            skipped += 1;
            continue;
        }

        const key = mem.trim(u8, trimmed[0..eq], &[_]u8{ ' ', '\t' });
        var value = trimmed[eq + 1 ..];

        // Strip quotes
        if (value.len >= 2) {
            if ((value[0] == '"' and value[value.len - 1] == '"') or
                (value[0] == '\'' and value[value.len - 1] == '\''))
            {
                value = value[1 .. value.len - 1];
            }
        }

        // Validate key
        var valid = key.len > 0;
        for (key) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '_') valid = false;
        }
        if (valid and value.len > 0) {
            if (!vault.set(key, value)) fatal("Nothing imported\n");
            count += 1;
        } else skipped += 1;
    }

    saveVault(&vault, passphrase, path);
    print_stderr("Imported {d} secrets\n", .{count});
    if (skipped > 0) print_stderr("Skipped {d} lines without a valid KEY=VALUE\n", .{skipped});
}

fn cmdExport() void {
    const path = getVaultPath();
    const passphrase = getPassphrase(.unused);

    var vault = loadVault(passphrase, path);
    defer vault.deinit();

    for (vault.entries[0..vault.count]) |entry| {
        // `import` would take the rest for entries of their own.
        if (mem.indexOfScalar(u8, entry.value, '\n') != null) print_stderr("Warning: {s} has several lines, which import cannot read\n", .{entry.key});
        write_stdout(entry.key);
        write_stdout("=");
        write_stdout(entry.value);
        write_stdout("\n");
    }
}

fn writeJsonEscaped(s: []const u8) void {
    for (s) |ch| {
        switch (ch) {
            '"' => write_stdout("\\\""),
            '\\' => write_stdout("\\\\"),
            '\n' => write_stdout("\\n"),
            '\t' => write_stdout("\\t"),
            '\r' => write_stdout("\\r"),
            0...8, 11, 12, 14...31 => print_stdout("\\u{x:0>4}", .{ch}),
            else => {
                const b = [1]u8{ch};
                write_stdout(&b);
            },
        }
    }
}

fn writeShellEscaped(s: []const u8) void {
    for (s) |ch| {
        if (ch == '\'') {
            write_stdout("'\\''");
        } else {
            const b = [1]u8{ch};
            write_stdout(&b);
        }
    }
}

fn cstr(s: [*:0]const u8) []const u8 {
    return mem.sliceTo(s, 0);
}

fn printHelp() void {
    write_stdout(
        \\secrets v1.0.0 — Encrypted secret manager
        \\
        \\Commands:
        \\  set KEY [VALUE]   Store a secret (prompts if no value)
        \\  get KEY           Retrieve a secret
        \\  list              List all stored key names
        \\  delete KEY        Remove a secret
        \\  env               Output as shell exports (for eval)
        \\  env --json        Output as JSON
        \\  import            Import KEY=VALUE lines from stdin
        \\  export            Export all as KEY=VALUE
        \\  version           Show version
        \\
        \\Setup — add to .zshrc / .bashrc:
        \\  eval "$(secrets env 2>/dev/null)"
        \\
        \\Crypto: AES-256-GCM + Argon2id (t=3, 64 MiB, p=1); reads legacy PBKDF2 vaults
        \\Vault:  ~/.config/secrets/vault.qvlt
        \\Env:    SECRETS_PASSPHRASE, SECRETS_DIR
        \\
    );
}

// ── Main ──

pub fn main(init: std.process.Init) !void {
    // Cross-platform arg parsing via Zig 0.16 std.process.Init
    var args_iter = std.process.Args.Iterator.init(init.minimal.args);
    var args_buf: [128][*:0]const u8 = undefined;
    var argc: usize = 0;
    while (args_iter.next()) |arg| {
        if (argc >= 128) break;
        args_buf[argc] = arg;
        argc += 1;
    }
    const args: [][*:0]const u8 = args_buf[0..argc];

    if (args.len < 2) {
        printHelp();
        return;
    }

    const cmd = cstr(args[1]);
    const rest = args[2..];

    if (mem.eql(u8, cmd, "set") or mem.eql(u8, cmd, "put")) {
        cmdSet(rest);
    } else if (mem.eql(u8, cmd, "get") or mem.eql(u8, cmd, "read")) {
        cmdGet(rest);
    } else if (mem.eql(u8, cmd, "delete") or mem.eql(u8, cmd, "rm")) {
        cmdDelete(rest);
    } else if (mem.eql(u8, cmd, "list") or mem.eql(u8, cmd, "ls")) {
        cmdList();
    } else if (mem.eql(u8, cmd, "env")) {
        const json = rest.len > 0 and mem.eql(u8, cstr(rest[0]), "--json");
        cmdEnv(json);
    } else if (mem.eql(u8, cmd, "import")) {
        cmdImport();
    } else if (mem.eql(u8, cmd, "export")) {
        cmdExport();
    } else if (mem.eql(u8, cmd, "version") or mem.eql(u8, cmd, "--version")) {
        write_stdout("secrets v1.0.0\n");
    } else if (mem.eql(u8, cmd, "help") or mem.eql(u8, cmd, "--help")) {
        printHelp();
    } else {
        print_stderr("Unknown command: {s}\nRun 'secrets help'\n", .{cmd});
        c.exit(1);
    }
}

// ── Tests ──
//
// Exercise the pure vault primitives (serialize/deserialize, set bounds,
// encrypt/decrypt) that the CLI I/O layer sits on top of. Findings 1-3 of the
// 2026-07 audit (KDF mislabel, unchecked RNG, unbounded write path) had zero
// coverage before these; the KDF is additionally pinned to an external vector.

const testing = std.testing;

test "serialize/deserialize roundtrip" {
    var v = Vault{};
    defer v.deinit();
    try testing.expect(v.set("API_KEY", "sk-secret-123"));
    try testing.expect(v.set("DB_URL", "postgres://user:pw@host/db"));
    try testing.expect(v.set("EMPTY", "")); // zero-length value is legal

    var buf: [4096]u8 = undefined;
    const n = v.serialize(&buf).?;

    var v2 = Vault.deserialize(buf[0..n]);
    defer v2.deinit();
    try testing.expectEqual(@as(usize, 3), v2.count);
    try testing.expectEqualStrings("sk-secret-123", v2.get("API_KEY").?);
    try testing.expectEqualStrings("postgres://user:pw@host/db", v2.get("DB_URL").?);
    try testing.expectEqualStrings("", v2.get("EMPTY").?);
    try testing.expect(v2.get("MISSING") == null);
}

test "set enforces key/value bounds" {
    var v = Vault{};
    defer v.deinit();

    try testing.expect(!v.set("", "x")); // empty key rejected

    var big_key: [MAX_KEY_LEN + 1]u8 = undefined;
    @memset(&big_key, 'k');
    try testing.expect(!v.set(&big_key, "x")); // oversize key rejected

    const big_val = try testing.allocator.alloc(u8, MAX_VALUE_LEN + 1);
    defer testing.allocator.free(big_val);
    @memset(big_val, 'v');
    try testing.expect(!v.set("K", big_val)); // oversize value rejected

    try testing.expectEqual(@as(usize, 0), v.count); // nothing stored

    // A max-length value at exactly the limit is accepted.
    try testing.expect(v.set("K", big_val[0..MAX_VALUE_LEN]));
    try testing.expectEqual(@as(usize, 1), v.count);
}

test "set update frees old value (no leak) and overwrites" {
    var v = Vault{};
    defer v.deinit();
    try testing.expect(v.set("K", "first"));
    try testing.expect(v.set("K", "second-longer"));
    try testing.expectEqual(@as(usize, 1), v.count);
    try testing.expectEqualStrings("second-longer", v.get("K").?);
}

test "serialize refuses to overflow the buffer" {
    var v = Vault{};
    defer v.deinit();
    try testing.expect(v.set("KEY", "0123456789ABCDEF"));
    var tiny: [8]u8 = undefined; // too small for even one entry + terminator
    try testing.expect(v.serialize(&tiny) == null);
}

test "encryptVault/decryptVault v2 roundtrip + wrong passphrase" {
    var v = Vault{};
    defer v.deinit();
    try testing.expect(v.set("TOKEN", "hunter2"));

    var pt: [1024]u8 = undefined;
    const pt_len = v.serialize(&pt).?;

    var enc: [1024 + HEADER_LEN]u8 = undefined;
    const enc_len = encryptVault(pt[0..pt_len], "correct horse battery staple", &enc);
    try testing.expectEqual(VERSION_ARGON2, enc[4]); // new writes are v2

    var out: [1024]u8 = undefined;
    try testing.expect(decryptVault(enc[0..enc_len], "wrong passphrase", &out) == null);

    const dec_len = decryptVault(enc[0..enc_len], "correct horse battery staple", &out).?;
    var v2 = Vault.deserialize(out[0..dec_len]);
    defer v2.deinit();
    try testing.expectEqualStrings("hunter2", v2.get("TOKEN").?);
}

test "decryptVault reads a legacy v1 (PBKDF2) vault" {
    var v = Vault{};
    defer v.deinit();
    try testing.expect(v.set("LEGACY", "v1value"));

    var pt: [1024]u8 = undefined;
    const pt_len = v.serialize(&pt).?;

    // Hand-build a v1 blob the way the pre-Argon2id tool wrote it.
    var salt: [SALT_LEN]u8 = undefined;
    @memset(&salt, 0xAB);
    var nonce: [NONCE_LEN]u8 = undefined;
    @memset(&nonce, 0xCD);
    var key = deriveKeyPbkdf2("legacy-pass", &salt);
    defer @memset(&key, 0);

    var blob: [1024]u8 = undefined;
    @memcpy(blob[0..4], &MAGIC);
    blob[4] = VERSION_PBKDF2;
    @memcpy(blob[5 .. 5 + SALT_LEN], &salt);
    @memcpy(blob[5 + SALT_LEN .. 5 + SALT_LEN + NONCE_LEN], &nonce);
    var tag: [TAG_LEN]u8 = undefined;
    const ct = blob[HEADER_LEN .. HEADER_LEN + pt_len];
    Aes256Gcm.encrypt(ct, &tag, pt[0..pt_len], "", nonce, key);
    @memcpy(blob[5 + SALT_LEN + NONCE_LEN .. HEADER_LEN], &tag);
    const blob_len = HEADER_LEN + pt_len;

    var out: [1024]u8 = undefined;
    const dec_len = decryptVault(blob[0..blob_len], "legacy-pass", &out).?;
    var v2 = Vault.deserialize(out[0..dec_len]);
    defer v2.deinit();
    try testing.expectEqualStrings("v1value", v2.get("LEGACY").?);
}

test "a vault that is not read whole is not complete" {
    var v = Vault{};
    defer v.deinit();
    try testing.expect(v.set("A", "1"));
    try testing.expect(v.set("B", "2"));
    var buf: [64]u8 = undefined;
    const n = v.serialize(&buf).?;
    var other_buf: [64]u8 = undefined;
    // Every shorter one, one with more behind it, and one with a length that is too large.
    for (0..n) |cut| {
        var part = Vault.deserialize(buf[0..cut]);
        defer part.deinit();
        try testing.expect(!part.complete);
    }
    inline for (.{ .{ n + 1, n, 1 }, .{ n, 3, 0x7f } }) |x| {
        buf[n] = 0;
        const was = buf[x[1]];
        buf[x[1]] = x[2];
        defer buf[x[1]] = was;
        var other = Vault.deserialize(buf[0..x[0]]);
        defer other.deinit();
        try testing.expect(!other.complete);
        try testing.expectEqual(null, other.serialize(&other_buf));
    }
    var whole = Vault.deserialize(buf[0..n]);
    defer whole.deinit();
    try testing.expect(whole.complete);
    try testing.expectEqual(2, whole.count);
}

test "decryptVault rejects bad magic / unknown version / truncation" {
    var out: [64]u8 = undefined;
    // Too short for a header.
    try testing.expect(decryptVault("QVLT", "p", &out) == null);
    // Valid length, wrong magic.
    var bad: [HEADER_LEN]u8 = @splat(0);
    try testing.expect(decryptVault(&bad, "p", &out) == null);
    // Right magic, unknown version byte.
    @memcpy(bad[0..4], &MAGIC);
    bad[4] = 0x7F;
    try testing.expect(decryptVault(&bad, "p", &out) == null);
}

// External anchor: RFC 9106 §5.3 Argon2id test vector. Pins the KDF this vault
// depends on to an output produced by neither this repo nor its author.
test "argon2id RFC 9106 known-answer (external anchor)" {
    const password: [32]u8 = @splat(0x01);
    const salt: [16]u8 = @splat(0x02);
    const secret: [8]u8 = @splat(0x03);
    const ad: [12]u8 = @splat(0x04);

    var dk: [32]u8 = undefined;
    try argon2.kdf(
        testing.allocator,
        &dk,
        &password,
        &salt,
        .{ .t = 3, .m = 32, .p = 4, .secret = &secret, .ad = &ad },
        .argon2id,
        testing.io,
    );

    const want = [_]u8{
        0x0d, 0x64, 0x0d, 0xf5, 0x8d, 0x78, 0x76, 0x6c,
        0x08, 0xc0, 0x37, 0xa3, 0x4a, 0x8b, 0x53, 0xc9,
        0xd0, 0x1e, 0xf0, 0x45, 0x2d, 0x75, 0xb6, 0x5e,
        0xb5, 0x25, 0x20, 0xe9, 0x6b, 0x01, 0xe6, 0x59,
    };
    try testing.expectEqualSlices(u8, &want, &dk);
}
