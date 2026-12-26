# Audit of zig_age

26 Dec 2026, by an agent that did not write the code. Audited: the code as of commit 27285435. Zig 0.17.0
with the forge's patches, x86_64 Linux, ReleaseSafe.

**Verdict: sound.** Nothing was found to mend in the library or the tools.

## Read

All of `src/`, the command line tools included, and `tools/fuzz.zig`, `guard.zig`, `mutate.py`, against
C2SP's age specification and the source of age 1.4.0. README's first sentence agrees with the code.

## Run

| What | How | Result |
|---|---|---|
| age 1.4.0 (`27282b6f`), as a library | a generator written for this: 3,493,435 files to X25519, post-quantum, SSH and passphrase keys, with changed stanzas, header text, MACs, chunk order and flags, armor and cuts, the MAC made again after changes to the header | 973,554 complete, with the same content on both sides; no file that age refuses was taken, but for the first point below. No crash, no leak |
| C2SP's CCTV | the vectors at commit b88c4b2 compared with `testdata/cctv` | the same 147 files, the whole set; all pass |
| Large input | 1024 stanzas of each kind that all have to be tried, headers and lines over the limits, 50 MB without a line feed, white space, two scrypt stanzas of factor 22 | at most 0.44 s and 7 MiB; the scrypt stanzas are refused before any work |
| `tools/compare_age.py` | age 1.4.0 built from source | 250 cases, 242 files exchanged, no failure |
| `tools/exchange_rage.py` | rage 0.13.0 | 140 checks, no failure |
| `fuzz-age` | 6 seeds, 60 s each | 1,220,373 runs, no failure |
| Tests, mutations, `zig-lens --strict` | | 44 of 44; 112 mutations, 111 caught, the survivor is `armor:86`, explained in `MUTATIONS.md`; clean |

Where zig_age and age differ:

- After armor, age takes up to 1023 bytes of white space and zig_age 1024.
- zig_age checks the shape of every scrypt stanza, and that it is alone, before any key is tried. age
  does it when it gets to a passphrase, so it may read such a file with another key.
- A file key that is not 16 bytes long is refused; age takes one from an SSH stanza.
- When armor is damaged at its end, zig_age may have handed out authentic chunks that age holds back.
  Both end with an error.

## Mended

- `fuzz-age` stopped with "another key" when it had put a tab in place of the space in an SSH public key,
  which is the same key.

## To know

- A file for a passphrase can ask for 4 GiB before anything about it is known to be right. That is age's
  limit too, and in README; a service sets `max_work_factor`.

## Not looked at

- Constant time. Copies of keys on the stack are searched for by the library's own test only.
- `zig_ssh/src/key_file.zig`, beyond damaged key files in `fuzz-age`, and the ML-KEM-768 underneath.
- macOS.
