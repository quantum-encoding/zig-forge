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

# id, what it breaks, file, snippet, replacement, suite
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
     "return g.segments != 0;", "return g.segments != 0 or true;", "open"),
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
     "&now.salt, &v.binary.salt))\n            return error.ConcurrentUpdate;", "&now.salt, &v.binary.salt)) {}", "update"),
    ("last-slot", "the last key slot can be removed by accident", "volume.zig",
     "if (!others) return error.LastKeyslot;", "std.mem.doNotOptimizeAway(others);", "update"),
    ("foreign-key", "a slot can be made for a key that is not the volume's", "volume.zig",
     "if (g.segments != 0 and try v.matches(&c, key)) break g.id;", "if (g.segments != 0 and (try v.matches(&c, key) or true)) break g.id;", "update"),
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
]


def run(zig, work, corpus, m):
    name, what, file, find, replace, suite = m
    root = os.path.join(work, name)
    shutil.copytree(os.path.join(HERE, "src"), os.path.join(root, "src"), dirs_exist_ok=True)
    path = os.path.join(root, "src", file)
    text = open(path, encoding="utf-8").read()
    if text.count(find) != 1:
        return name, "invalid", f"snippet occurs {text.count(find)} times"
    open(path, "w", encoding="utf-8").write(text.replace(find, replace))
    entry = "corpus.zig" if suite == "corpus" else f"{suite}_test.zig"
    base = [zig, "build-exe" if suite == "corpus" else "test", "--dep", "zig_luks", f"-Mroot=src/{entry}",
            "-Mzig_luks=src/root.zig", "--cache-dir", "cache"]
    if suite == "corpus":
        if not corpus:
            return name, "invalid", "needs --corpus"
        base += ["--name", "check"]
    p = subprocess.run(base, cwd=root, capture_output=True, text=True, errors="replace", timeout=900)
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
