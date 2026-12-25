# Mutation tests

Each mutation breaks one rule in the source and runs the whole suite (`zig build test`). A
mutation that does not compile is an error in the list, not a catch. Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <scratch-dir>
```

The tool works on private copies, four at a time, so the tree is never edited.

Recorded 25 Dec 2026 with Zig 0.17.0 (patched forge toolchain).

Two mutants were replaced because they change nothing: "a mark after an isolate initiator or PDI
takes its type" (N1 treats those types as neutral, exactly like ON), and "U+2329 is not mapped to
U+3008" (BD16 looks brackets up by their closing half, so only the U+232A mapping is read).

| mutation | file | result | tests red |
|---|---|---|---|
| `bidi-depth`: one embedding level too few | `src/bidi.zig` | red | 1: BidiTest.txt, every line in every paragraph direction |
| `bidi-fsi`: FSI with no strong character is RTL | `src/bidi.zig` | red | 2: BidiCharacterTest.txt, every line; BidiTest.txt, every line in every paragraph direction |
| `bidi-overflow`: a PDI inside an overflowed isolate closes a valid one | `src/bidi.zig` | red | 1: BidiTest.txt, every line in every paragraph direction |
| `bidi-w1`: marks are neutral, not like the character before | `src/bidi.zig` | red | 1: BidiTest.txt, every line in every paragraph direction |
| `bidi-w2`: W2 dropped | `src/bidi.zig` | red | 2: BidiCharacterTest.txt, every line; BidiTest.txt, every line in every paragraph direction |
| `bidi-w4`: ES joins Arabic numbers | `src/bidi.zig` | red | 2: BidiCharacterTest.txt, every line; BidiTest.txt, every line in every paragraph direction |
| `bidi-w5`: terminators only before numbers | `src/bidi.zig` | red | 1: BidiTest.txt, every line in every paragraph direction |
| `bidi-w7`: W7 dropped | `src/bidi.zig` | red | 2: BidiCharacterTest.txt, every line; BidiTest.txt, every line in every paragraph direction |
| `bidi-n0-stack`: the bracket stack holds 62 | `src/bidi.zig` | red | 1: BidiCharacterTest.txt, every line |
| `bidi-n0-canon`: U+232A does not close U+3008 | `src/bidi.zig` | red | 1: BidiCharacterTest.txt, every line |
| `bidi-n0-nsm`: marks after a bracket do not follow it | `src/bidi.zig` | red | 1: BidiCharacterTest.txt, every line |
| `bidi-n0-context`: N0c ignores the context before | `src/bidi.zig` | red | 1: BidiCharacterTest.txt, every line |
| `bidi-x10`: sos ignores the run before | `src/bidi.zig` | red | 2: BidiCharacterTest.txt, every line; BidiTest.txt, every line in every paragraph direction |
| `bidi-link`: isolating runs are not joined | `src/bidi.zig` | red | 2: BidiCharacterTest.txt, every line; BidiTest.txt, every line in every paragraph direction |
| `bidi-l1`: trailing white space keeps its level | `src/bidi.zig` | red | 1: BidiTest.txt, every line in every paragraph direction |
| `bidi-l2`: runs at the lowest odd level are not reversed | `src/bidi.zig` | red | 2: BidiCharacterTest.txt, every line; BidiTest.txt, every line in every paragraph direction |
| `gb9c`: conjuncts are cut | `src/segment.zig` | red | 1: GraphemeBreakTest.txt, every line |
| `gb11`: emoji ZWJ sequences are cut | `src/segment.zig` | red | 1: GraphemeBreakTest.txt, every line |
| `gb12`: three flags join | `src/segment.zig` | red | 1: GraphemeBreakTest.txt, every line |
| `wb4`: marks break words | `src/segment.zig` | red | 1: WordBreakTest.txt, every line |
| `wb6`: WB6 does not look ahead | `src/segment.zig` | red | 1: WordBreakTest.txt, every line |
| `wb7c`: WB7c takes any letter | `src/segment.zig` | red | 1: WordBreakTest.txt, every line |
| `wb12`: WB12 dropped | `src/segment.zig` | red | 1: WordBreakTest.txt, every line |
| `lb8a`: a break after ZWJ | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb15a`: LB15a at any quote | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb15b`: LB15b dropped | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb15c`: LB15c dropped | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb19a`: East Asian quotes glue | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb20a`: word-initial hyphens break | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb21a`: LB21a joins Hebrew too | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb25`: brackets end a number | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb28a`: LB28a's lookahead dropped | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb30`: LB30 for wide brackets | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb30a`: flags break anywhere | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `script-bracket`: a closing bracket stays where it is | `src/script.zig` | red | 1: script runs agree with Pango on text without Script_Extensions |
| `script-mark`: a mark can start a run | `src/script.zig` | red | 1: script extensions: a danda joins Devanagari or Bengali, a mark never starts a run |
| `script-ext`: Script_Extensions ignored | `src/script.zig` | red | 1: script extensions: a danda joins Devanagari or Bengali, a mark never starts a run |
