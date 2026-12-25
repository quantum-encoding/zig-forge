#!/usr/bin/env python3
"""Break one rule at a time and check that a named suite notices.

    python3 -I tools/mutate.py <zig> <work dir> [--jobs N] [--log FILE] [mutation-id ...]

Each mutation is applied to its own copy of src/ under <work dir>; the tree is never touched.
Each replaces one exact snippet (it must occur exactly once) and builds only the suite named
with it. A mutant that does not compile is reported as invalid, not as caught. Appends one
line per finished mutant to --log and skips those already there, so a run can be resumed.
Exit 1 if any mutant survived or was invalid.
"""
import argparse
import concurrent.futures
import os
import re
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Suites a mutant is tried on, one after the other, when nothing says which should notice.
ANY = "rules,hostile,open,update,sector"

# id, what it breaks, file, snippet, replacement, suite or suites
M = [
    # ciphers
    ("xts-poly", "the tweak is reduced with 0x86", "xts.zig", "* 0x87)", "* 0x86)", "vectors"),
    ("xts-keys-swapped", "data and tweak keys change places", "xts.zig",
     ".tweak = Aes.initEnc(key[half..].*)", ".tweak = Aes.initEnc(key[0..half].*)", "vectors"),
    ("xts-partial-block", "a length that is not whole blocks is accepted", "xts.zig",
     "src.len % block_size != 0 or ", "", "vectors"),
    ("iv-per-sector", "large sectors count as one in the IV, not as 512-byte units", "xts.zig",
     "n +%= sector_size / 512;", "n +%= 1;", "open"),
    ("iv-start", "reads that start later use the wrong IV", "sector.zig",
     "c.iv_tweak +% sector *% (c.sector_size / 512)", "c.iv_tweak +% sector", "open"),
    ("iv-tweak", "the segment's iv_tweak is ignored", "sector.zig",
     "return c.iv_tweak +% sector", "return sector", "sector"),
    # key derivation
    ("argon2-variant", "argon2i headers are derived with argon2id", "kdf.zig",
     ".argon2i => .argon2i,", ".argon2i => .argon2id,", "vectors"),
    ("limit-iterations", "no ceiling on PBKDF2 iterations", "kdf.zig",
     "if (p.iterations > limits.pbkdf2_iterations) return error.KdfLimitExceeded;", "", "vectors"),
    ("limit-memory", "no ceiling on Argon2 memory", "kdf.zig",
     " or a.memory_kib > limits.argon2_memory_kib", "", "vectors"),
    ("limit-work", "no ceiling on Argon2 time x memory", "kdf.zig",
     "if (@as(u64, a.time) * a.memory_kib > limits.argon2_work_kib) return error.KdfLimitExceeded;", "", "vectors"),
    # splitter
    ("af-counter", "the diffuser's block counter is little-endian", "af.zig",
     "writeInt(u32, &be, counter, .big)", "writeInt(u32, &be, counter, .little)", "open"),
    ("af-stripes", "one stripe fewer is merged", "af.zig",
     "    for (0..stripes - 1) |i| {\n        xorInto(a, material", "    for (1..stripes - 1) |i| {\n        xorInto(a, material", "open"),
    # header
    ("checksum-ignored", "the header checksum is not compared", "header.zig",
     "return error.ChecksumMismatch;", "{}", "open"),
    ("seqid-order", "the older of two valid copies wins", "volume.zig",
     "second.binary.seqid > first.binary.seqid", "second.binary.seqid < first.binary.seqid", "open"),
    ("no-secondary-search", "a dead primary is not replaced by the secondary", "volume.zig",
     "for (header.sizes) |offset| {", "for (header.sizes[1..]) |offset| {", "open"),
    ("header-fits", "a key slot area past the end of the storage is accepted", "volume.zig",
     "if (doc.headerEnd() > try storage.size()) return error.EndOfStorage;", "_ = .{ storage, doc };", "hostile"),
    # metadata
    ("json-tail", "bytes after the JSON are ignored", "metadata.zig",
     "if (!std.mem.allEqual(u8, json_area[end..], 0)) return error.InvalidMetadata;", "", "corpus"),
    ("json-duplicates", "a repeated key replaces the first", "metadata.zig",
     ".duplicate_field_behavior = .@\"error\"", ".duplicate_field_behavior = .use_last", "hostile"),
    ("json-depth", "no limit on nesting", "metadata.zig",
     "if (depth > max_depth) return error.InvalidMetadata;", "", "hostile"),
    ("json-tokens", "no limit on the number of tokens", "metadata.zig",
     "if (tokens > max_json_tokens) return error.InvalidMetadata;", "", "hostile"),
    ("decimal-signs", "numbers with '+' and '_' are accepted", "metadata.zig",
     "for (s) |c| if (!std.ascii.isDigit(c)) return error.InvalidMetadata;", "", "hostile"),
    ("slot-alias", "\"00\" is a second name for slot 0", "metadata.zig",
     "if (key.len > 1 and key[0] == '0') return error.InvalidMetadata;", "", "hostile"),
    ("area-in-header", "a key slot area may lie over the header", "metadata.zig",
     "a.offset < 2 * d.hdr_size or ", "", "hostile"),
    ("area-past-end", "a key slot area may lie over the data", "metadata.zig",
     " or end > d.headerEnd()", "", "hostile"),
    ("area-overlap", "two key slots may share an area", "metadata.zig",
     "if (a.offset < o.area.offset + o.area.size and o.area.offset < end) return error.InvalidMetadata;", "_ = o;", "corpus"),
    ("area-too-small", "a key slot larger than its area is accepted", "metadata.zig",
     "if (af.splitSize(k.key_size) > k.area.size) return error.InvalidMetadata;", "", "hostile"),
    ("slot-without-digest", "a key slot no digest covers is accepted", "metadata.zig",
     "if (owners != 1) return error.InvalidMetadata;", "", "hostile"),
    ("short-digest", "a digest of any length is accepted", "metadata.zig",
     "if (c.digest_len != 20 and c.digest_len != c.hash.digestLength()) return error.InvalidMetadata;", "", "hostile"),
    ("segment-over-header", "the data may start inside the header", "metadata.zig",
     "if (minimum != 0 and minimum < d.headerEnd()) return error.InvalidMetadata;", "", "hostile"),
    ("requirements", "mandatory requirements are ignored when unlocking", "volume.zig",
     "        errdefer key.wipe();\n        if (v.doc.requirements.len != 0) return error.UnsupportedRequirements;",
     "        errdefer key.wipe();", "hostile"),
    ("cipher-name", "any key slot cipher is taken for AES-XTS", "metadata.zig",
     "std.mem.eql(u8, k.area.encryption, xts.SectorCipher.name) and ", "", "hostile"),
    # unlocking
    ("digest-skipped", "whatever a passphrase decrypts to is the volume key", "volume.zig",
     "if (!try v.matches(&check, key)) {", "if (try v.matches(&check, key) and false) {", "open"),
    ("ignore-priority", "slots marked \"ignore\" are tried", "volume.zig",
     "[_]metadata.Priority{ .prefer, .normal }", "[_]metadata.Priority{ .prefer, .normal, .ignore }", "open"),
    ("unbound-slot", "the key of an unbound slot is taken for the volume key", "metadata.zig",
     "return g.keyslots >> id & 1 == 1;", "return g.keyslots >> id & 1 == 1 or true;", "open"),
    ("digest-salt", "a digest salt of another size is used", "metadata.zig",
     "if (try decodeBase64(try string(o, \"salt\"), &salt) != salt_size) return error.InvalidMetadata;",
     "_ = try decodeBase64(try string(o, \"salt\"), &salt);", ANY),
    # updates
    ("update-in-place", "the only good header copy is overwritten first", "volume.zig",
     "if (v.redundancy == .primary_only) .secondary else .primary;", "if (v.redundancy == .primary_only) .primary else .secondary;", "crash"),
    ("sync-between-copies", "both copies are written before a sync", "volume.zig",
     "copy_bytes);\n        try storage.sync();\n    }", "copy_bytes);\n        if (copy != first) try storage.sync();\n    }", "crash"),
    ("sync-material", "the header may reach the disk before the key material", "volume.zig",
     "try v.storage.write(n.area_offset, material);\n        try v.storage.sync();",
     "try v.storage.write(n.area_offset, material);", "crash"),
    ("wipe-before-commit", "changing a key destroys the old slot first", "volume.zig",
     "        try v.writeSlot(entropy, slot, v.doc.digestOfKeyslot(slot).?.id, &key, new, options);\n        try v.wipe(entropy, area.offset, area.size);",
     "        try v.wipe(entropy, area.offset, area.size);\n        try v.writeSlot(entropy, slot, v.doc.digestOfKeyslot(slot).?.id, &key, new, options);", "crash"),
    ("no-wipe-change", "the old material stays after a change", "volume.zig",
     "        try v.wipe(entropy, area.offset, area.size);\n        return slot;", "        std.mem.doNotOptimizeAway(area);\n        return slot;", "update"),
    ("no-scrub", "repair leaves unreferenced key slot space alone", "volume.zig",
     "try v.wipe(entropy, at, gap_end - at);", "", "update"),
    ("stale-writer", "a header changed by someone else is overwritten", "volume.zig",
     "&now.salt, &v.binary.salt))\n            return error.ConcurrentUpdate;", "&now.salt, &v.binary.salt)) {}", "rules"),
    ("last-slot", "the last key slot can be removed by accident", "volume.zig",
     "if (!others) return error.LastKeyslot;", "std.mem.doNotOptimizeAway(others);", "update"),
    ("foreign-key", "a slot can be made for a key that is not the volume's", "volume.zig",
     "if (!try v.matches(&check, key)) return error.WrongVolumeKey;", "_ = try v.matches(&check, key);", "update"),
    ("weak-kdf", "PBKDF2 with one iteration is accepted for new slots", "volume.zig",
     "p.iterations < 1000 or ", "", "update"),
    ("format-keeps-old", "format leaves the old content before the data", "volume.zig",
     "try storage.write(at, &zeros);", "{}", "update"),
    ("restore-seqid", "a restored header can lose against the one it replaces", "volume.zig",
     "binary.seqid = @max(binary.seqid, current.binary.seqid);", "binary.seqid +|= 0;", "update"),
    ("restore-foreign", "another volume's backup is restored without force", "volume.zig",
     "if (!same and !options.force) return error.BackupMismatch;", "std.mem.doNotOptimizeAway(same);", "update"),
    # sector layer
    ("range", "requests past the last sector reach the device", "sector.zig",
     "if (first > d.sector_count or n > d.sector_count - first) return error.OutOfRange;", "_ = .{ first, n };", "open"),
    ("segment-size", "a segment larger than the device is accepted", "sector.zig",
     "if (count == 0 or count > available)", "if (count == 0)", "sector"),
    ("small-crypt-sector", "crypt sectors smaller than the device's are accepted", "sector.zig",
     "if (ss % lower.sector_size != 0 or layout.offset % lower.sector_size != 0) return error.UnsupportedSectorSize;",
     "if (layout.offset % lower.sector_size != 0) return error.UnsupportedSectorSize;", "sector"),
    ("scratch-wiped", "the last plaintext-derived sector stays in the scratch buffer", "sector.zig",
     "std.crypto.secureZero(u8, c.scratch);", "", "sector"),
    # ---- second set, written by the audit of 25 Dec 2026 (AUDIT.md) ----
    ("limit-lanes", "no ceiling on Argon2 lanes", "kdf.zig", "a.lanes > limits.argon2_lanes or ", "", "vectors"),
    ("lanes-u24", "more lanes than Argon2 defines reach the primitive", "kdf.zig", "a.lanes > std.math.maxInt(u24) or ", "", "vectors"),
    ("lanes-memory", "less than 8 blocks per lane is accepted", "kdf.zig", " or a.memory_kib / 8 < a.lanes", "", "vectors"),
    ("time-zero", "zero Argon2 passes are accepted", "kdf.zig", "a.time == 0 or ", "", "vectors"),
    ("long-password", "a password longer than a block is cut, not hashed", "kdf.zig", "H.hash(password, &short, .{});", "short = password[0..H.digest_length].*;", "vectors"),
    ("version", "a LUKS1 header is parsed as LUKS2", "header.zig", "if (std.mem.readInt(u16, raw[6..8], .big) != 2) return error.UnsupportedVersion;", "", ANY),
    ("header-size", "any header size is accepted", "header.zig", "if (std.mem.indexOfScalar(u64, &sizes, hdr_size) == null) return error.InvalidHeader;",
     "if (hdr_size < 8192 or hdr_size > max_size) return error.InvalidHeader;", ANY + ",corpus"),
    ("header-offset", "a copy may claim to be somewhere else", "header.zig", "if (std.mem.readInt(u64, raw[256..264], .big) != offset) return error.InvalidHeader;", "", ANY + ",corpus"),
    ("secondary-size", "the second copy's size need not match its place", "header.zig", "if (offset != (if (copy == .primary) 0 else hdr_size)) return error.InvalidHeader;", "", ANY + ",corpus"),
    ("json-size", "json_size may contradict the header", "metadata.zig", 'if (try decimal(config, "json_size") != d.hdr_size - header.bin_size) return error.InvalidMetadata;', "", ANY),
    ("keyslots-limit", "no ceiling on the key slot area", "metadata.zig", "d.keyslots_size > max_keyslots_area or ", "", ANY + ",corpus"),
    ("keyslots-align", "the key slot area need not be whole blocks", "metadata.zig", " or d.keyslots_size % 4096 != 0", "", ANY + ",corpus"),
    ("area-align", "a slot area may start inside a sector", "metadata.zig", "a.offset % 512 != 0 or ", "", ANY),
    ("area-size-align", "a slot area may end inside a sector", "metadata.zig", " or a.size % 512 != 0", "", ANY),
    ("segment-gap", "segment names may have gaps", "metadata.zig", "if (s.id >= all.len) return error.InvalidMetadata;", "", ANY + ",corpus"),
    ("segment-backup", "backup segments may come first", "metadata.zig", "if (s.backup != (s.id >= regular)) return error.InvalidMetadata;", "", ANY + ",corpus"),
    ("segment-digest", "a segment no digest covers is accepted", "metadata.zig", "if (owners == 0) return error.InvalidMetadata;", "std.mem.doNotOptimizeAway(owners);", ANY),
    ("segment-overlap", "segments may overlap", "metadata.zig", "if (o.offset >= s.offset and o.offset < end) return error.InvalidMetadata;", "std.mem.doNotOptimizeAway(end);", ANY + ",corpus"),
    ("segment-dynamic", "a segment without a size may be followed by another", "metadata.zig", "if (s.size == null and s.id != regular - 1) return error.InvalidMetadata;", "", ANY + ",corpus"),
    ("segment-align", "data may start inside a sector", "metadata.zig", "if (s.offset % 512 != 0) return error.InvalidMetadata;", "", ANY),
    ("segment-sectors", "a segment need not be whole crypt sectors", "metadata.zig", "if (s.size) |n| if (n % s.sector_size != 0) return error.InvalidMetadata;", "", ANY + ",corpus"),
    ("dangling-reference", "references to absent slots are accepted", "metadata.zig", "or !target.contains(v.string)", "or (!target.contains(v.string) and v.string.len == 0)", ANY),
    ("priority-range", "priority 3 reaches the enum", "metadata.zig", "if (p > 2) return error.InvalidMetadata;", "", ANY),
    ("stripes", "a slot with another stripe count is tried as if it had 4000", "metadata.zig", "stripes != af.stripes or ", "stripes == 0 or ", ANY),
    ("salt-size", "a short salt is used with whatever follows it", "metadata.zig", " or salt_len != salt_size", " or salt_len == 0", ANY),
    ("data-digest", "any digest of the data will do, not the first", "metadata.zig",
     "return g.keyslots >> id & 1 == 1;", "return g.keyslots >> id & 1 == 1 or (d.digestOfKeyslot(id) orelse return false).segments & 1 == 1;", ANY),
    ("prefer-first", "preferred slots are tried last", "volume.zig", "[_]metadata.Priority{ .prefer, .normal }", "[_]metadata.Priority{ .normal, .prefer }", ANY),
    ("passphrase-limit", "a passphrase of any length is hashed", "volume.zig", "if (passphrase.len > max_passphrase) return error.PassphraseTooLong;\n        if (only)", "if (only)", ANY),
    ("unbound-explicit", "an unbound slot opens when named", "volume.zig", "if (!v.doc.isBound(id)) return error.UnboundKeyslot;", "", ANY),
    ("reason", "a slot that could not be tried is reported as a wrong passphrase", "volume.zig", "if (err != error.WrongPassphrase) reason = err;", "std.mem.doNotOptimizeAway(&reason);", ANY),
    ("add-requirements", "slots are added to a volume with unknown requirements", "volume.zig",
     "if (v.doc.requirements.len != 0) return error.UnsupportedRequirements;\n        try options.check(passphrase);", "try options.check(passphrase);", ANY),
    ("remove-requirements", "slots are removed from a volume with unknown requirements", "volume.zig",
     "if (v.doc.requirements.len != 0) return error.UnsupportedRequirements;\n        const slot = v.doc", "const slot = v.doc", ANY),
    ("repair-requirements", "a volume with unknown requirements is scrubbed", "volume.zig",
     "if (v.doc.requirements.len != 0) return error.UnsupportedRequirements;\n        if (v.redundancy", "if (v.redundancy", ANY),
    ("layout-requirements", "data of a volume with unknown requirements is decrypted", "volume.zig",
     "if (v.doc.requirements.len != 0) return error.UnsupportedRequirements;\n        if (v.doc.segments.len != 1)", "if (v.doc.segments.len != 1)", ANY),
    ("layout-segments", "the first of several segments is taken for the data", "volume.zig", "if (v.doc.segments.len != 1) return error.UnsupportedSegment;", "", ANY),
    ("remove-no-wipe", "removing a slot only delists it", "volume.zig",
     "        try v.checkCurrent();\n        try v.wipe(entropy, area.offset, area.size);\n        try v.commit(entropy, &next);",
     "        try v.checkCurrent();\n        std.mem.doNotOptimizeAway(area);\n        try v.commit(entropy, &next);", ANY),
    ("writable-first", "an update that cannot be written is found out after the first write", "volume.zig",
     "try next.putKeyslot(id, digest, n);\n        try v.checkWritable(&next);", "try next.putKeyslot(id, digest, n);", ANY),
    ("writable-first-remove", "a slot is wiped before finding out that the header cannot be written", "volume.zig",
     "try next.removeKeyslot(id);\n        try v.checkWritable(&next);", "try next.removeKeyslot(id);", ANY),
    ("half-updated", "a volume whose update failed half way goes on writing", "volume.zig", "if (other.binary.seqid > v.binary.seqid) return error.ConcurrentUpdate;", "", "crash"),
    ("backup-damaged", "a damaged header is backed up", "volume.zig", "if (v.redundancy != .both) return error.HeaderDamaged;", "", ANY),
    ("restore-size", "a header is restored to storage too small for it", "volume.zig",
     "if (try storage.size() < @max(end, source.doc.segments.items[0].offset)) return error.EndOfStorage;", "", ANY),
    ("weak-random", "a random source that repeats itself makes a key", "volume.zig",
     "if (secret.eqlConstantTime(key.bytes[0 .. key.len / 2], key.bytes[key.len / 2 .. key.len])) return error.EntropyUnavailable;", "", ANY),
    ("same-salts", "both header copies get one salt", "volume.zig", "binary.salt = salts[@backingInt(copy)];", "binary.salt = salts[0];", ANY),
    ("uuid-version", "the UUID is not marked version 4", "volume.zig", "b[6] = b[6] & 0x0f | 0x40;", "", ANY),
    ("detached", "a detached header is not recognised", "volume.zig", "if (!s.backup and s.offset == 0) return true;", "std.mem.doNotOptimizeAway(s);", ANY),
    ("find-area", "a new slot may land on the next one", "metadata.zig", "if (at < end and k.area.offset < at + size) {", "if (at < end and k.area.offset <= at) {", ANY),
    ("allocator-wipes", "freed key material is not wiped", "secret.zig", "std.crypto.secureZero(u8, memory);", "", "root"),
    ("cipher-wiped", "the key schedule stays in memory", "sector.zig", "c.cipher.wipe();", "", ANY),
    ("xts-unit", "a data unit over 2^20 blocks is accepted", "xts.zig", " or src.len > max_unit", "", "rules"),
    ("iv-wrap", "sector numbers stop instead of wrapping at 2^64", "xts.zig", "n +%= sector_size / 512;", "n +|= sector_size / 512;", "rules"),
]


def run(zig, work, corpus, m):
    """The first suite that notices decides."""
    for suite in m[5].split(","):
        r = run_suite(zig, work, corpus, m[:5] + (suite,))
        if r[1] != "survived":
            return r[0], r[1], f"{suite}: {r[2]}" if "," in m[5] else r[2]
    return r


def run_suite(zig, work, corpus, m):
    name, what, file, find, replace, suite = m
    root = os.path.join(work, name)
    shutil.copytree(os.path.join(HERE, "src"), os.path.join(root, "src"), dirs_exist_ok=True)
    path = os.path.join(root, "src", file)
    text = open(path, encoding="utf-8").read()
    if text.count(find) != 1:
        return name, "invalid", f"snippet occurs {text.count(find)} times"
    open(path, "w", encoding="utf-8").write(text.replace(find, replace))
    entry = {"corpus": "corpus.zig", "root": "root.zig"}.get(suite, f"{suite}_test.zig")
    base = [zig, "build-exe" if suite == "corpus" else "test", "--dep", "zig_luks", f"-Mroot=src/{entry}",
            "-Mzig_luks=src/root.zig", "--cache-dir", "cache"]
    if suite == "corpus":
        if not corpus:
            return name, "invalid", "needs --corpus"
        base += ["--name", "check"]
    try:
        p = subprocess.run(base, cwd=root, capture_output=True, text=True, errors="replace", timeout=300)
    except subprocess.TimeoutExpired:
        return name, "red", "a test never finishes"
    out = p.stdout + p.stderr
    if suite == "corpus" and p.returncode == 0:
        p = subprocess.run([os.path.join(root, "check"), os.path.join(corpus, "images"), os.path.join(corpus, "expect.txt")],
                           capture_output=True, text=True, errors="replace", timeout=900)
        differs = re.findall(r"^differs: (\S+?):", p.stderr, re.M)
        return name, "red" if differs else "survived", "corpus: " + ", ".join(differs[:4]) + (f" and {len(differs) - 4} more" if len(differs) > 4 else "")
    if p.returncode == 0:
        return name, "survived", ""
    if re.search(r"^src/\S+: error: ", out, re.M):
        return name, "invalid", re.search(r"^src/\S+: error: .*", out, re.M)[0]
    # "error logs detected" is the runner's own complaint, after another test failed and leaked.
    failed = re.findall(r"^\d+/\d+ \w+\.test\.(.+?)\.\.\.(?!OK|.*error logs detected)", out, re.M)
    return name, "red" if failed else "invalid", "; ".join(failed[:3]) or out[-300:].replace("\n", " ")


def main():
    a = argparse.ArgumentParser()
    a.add_argument("zig")
    a.add_argument("work")
    a.add_argument("--jobs", type=int, default=2)
    a.add_argument("--log")
    a.add_argument("--corpus", help="a finished work dir of tools/cryptsetup_corpus.sh")
    a.add_argument("ids", nargs="*")
    a = a.parse_args()
    zig, corpus = os.path.abspath(a.zig), a.corpus and os.path.abspath(a.corpus)
    log = a.log or os.path.join(a.work, "results.txt")
    done = {l.split("\t")[0]: l.rstrip("\n").split("\t") for l in open(log)} if os.path.exists(log) else {}
    todo = [m for m in M if (not a.ids or m[0] in a.ids) and m[0] not in done]
    with concurrent.futures.ThreadPoolExecutor(a.jobs) as pool, open(log, "a") as f:
        for r in concurrent.futures.as_completed([pool.submit(run, zig, a.work, corpus, m) for m in todo]):
            r = r.result()
            done[r[0]] = list(r)
            f.write("\t".join(r) + "\n")
            f.flush()
            print(f"{r[0]}: {r[1]}  {r[2][:150]}", flush=True)
    rows = [m for m in M if m[0] in done]
    print("\n| mutation | file | suite | result | caught by |\n|---|---|---|---|---|")
    for m in rows:
        print(f"| `{m[0]}`: {m[1]} | `{m[2]}` | {m[5]} | {done[m[0]][1]} | {done[m[0]][2]} |")
    bad = [m[0] for m in rows if done[m[0]][1] != "red"]
    print(f"\n{len(rows)} mutations, {len(rows) - len(bad)} red" + (f"; not red: {', '.join(bad)}" if bad else ""))
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
