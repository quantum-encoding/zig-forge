#!/usr/bin/env python3
"""Generate src/emoji.bin: the strings of the properties of strings of ECMA-262.

    python3 -I tools/gen_emoji.py <dir with the two files> <src dir>

The files come from https://www.unicode.org/Public/17.0.0/emoji/ and are refused unless their
sha256 matches the list below.

A list for each property, in the order of ORDER: its count and its length in bytes, both u16, then
the sequences, sorted. Each is one byte, characters shared with the one before << 4 | characters
that follow, and for each of those its distance from the character of the one before at that place
(from 0 where it had none), zigzag, LEB128.
"""
import hashlib, os, struct, sys

SHA = {
    "emoji-sequences.txt": "12cc8267dc33cbd11ed32bcf6fc5dc2ad9c7a77bae1bdfba2f41b1b9b3ead8dd",
    "emoji-zwj-sequences.txt": "5b25441daed2322b068c5e70cda522946a4f0274df864445a1965a92e5fc5cad",
}
ORDER = ["Basic_Emoji", "Emoji_Keycap_Sequence", "RGI_Emoji_Modifier_Sequence", "RGI_Emoji_Flag_Sequence",
         "RGI_Emoji_Tag_Sequence", "RGI_Emoji_ZWJ_Sequence"]
src, out = sys.argv[1], sys.argv[2]
sets = {n: set() for n in ORDER}
for name, want in SHA.items():
    data = open(os.path.join(src, name), "rb").read()
    if hashlib.sha256(data).hexdigest() != want:
        sys.exit("sha256 mismatch: " + name)
    for line in data.decode("utf-8").splitlines():
        # `#` is also a keycap's first character, but only written as its number.
        f = [x.strip() for x in line.split("#")[0].split(";")]
        if len(f) < 2:
            continue
        if ".." in f[0]:
            a, b = f[0].split("..")
            sets[f[1]].update((c,) for c in range(int(a, 16), int(b, 16) + 1))
        else:
            sets[f[1]].add(tuple(int(x, 16) for x in f[0].split()))


def leb(n):
    r = bytearray()
    while True:
        r.append(n & 0x7F | (0x80 if n > 0x7F else 0))
        n >>= 7
        if not n:
            return bytes(r)


blob, longest = bytearray(), 0
for name in ORDER:
    b, prev = bytearray(), ()
    for s in sorted(sets[name]):
        longest = max(longest, len(s))
        k = 0
        while k < min(len(s), len(prev)) and s[k] == prev[k]:
            k += 1
        b.append(k << 4 | len(s) - k)
        for i in range(k, len(s)):
            d = s[i] - (prev[i] if i < len(prev) else 0)
            b += leb(d << 1 if d >= 0 else -d * 2 - 1)
        prev = s
    print(name, len(sets[name]), len(b))
    blob += struct.pack("<HH", len(sets[name]), len(b)) + b
assert longest < 16
open(os.path.join(out, "emoji.bin"), "wb").write(blob)
print(len(blob), "bytes, longest", longest)
