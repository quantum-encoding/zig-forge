# How zig_luks is tested

```sh
zig build test                                       # 63 tests: vectors, cryptsetup volumes, hostile headers, power cuts
zig build fuzz --fuzz=300K                           # coverage-guided, on the metadata parser
tools/interop.sh <empty dir> zig-out/bin/zluks       # both directions against the installed cryptsetup
tools/cryptsetup_corpus.sh <empty dir> <zig>         # verdicts on cryptsetup's own malformed headers
python3 tools/cli_test.py <empty dir> zig-out/bin/zluks                  # zluks on a pseudo-terminal
zig build answer && python3 -I tools/differential.py <empty dir> zig-out/bin/luks-answer --seconds 60   # against libcryptsetup
zig build sequence-fuzz && zig-out/bin/luks-sequence-fuzz <seed> <seconds>   # updates on a failing disk
python3 -I tools/mutate.py <zig> <empty dir> --corpus <the corpus dir>    # MUTATIONS.md
```

Results on 25 Dec 2026, x86_64 Linux, the forge's patched Zig 0.17.0, cryptsetup 2.8.1:

| check | result |
|---|---|
| `zig build test` | 63 of 63 in Debug, ReleaseSafe and ReleaseFast |
| XTS vectors in it | 264: 240 NIST CAVP, 24 from OpenSSL's IEEE 1619 list |
| Argon2 vectors in it | 2 from RFC 9106; the reference implementation's: 4 in Debug, 14 in release modes |
| PBKDF2 vectors in it | 4: RFC 7914 (SHA-256) and RFC 6070 (SHA-1); 4 answers of OpenSSL's for long passwords, SHA-3 and BLAKE2b |
| volumes cryptsetup made and encrypted, in it | 2 of 2 decrypt, and re-encrypting gives its ciphertext bit for bit |
| headers mutated at random, in it | 20000, no crash |
| `zig build fuzz --fuzz=300K` | 302932 runs, 1700 distinct, no crash |
| `tools/cryptsetup_corpus.sh` | 83 of 83 verdicts agree with cryptsetup 2.8.1's `luks2-validation-test` |
| `tools/interop.sh` | 9 of 9 scenarios; also with cryptsetup 2.8.9 before the last changes |
| `tools/cli_test.py` | 31 of 31 |
| `tools/differential.py` | 203058 volumes, 54400 opened by both; every difference is one that `AUDIT.md` lists |
| `luks-sequence-fuzz` | 135864 updates on 5661 volumes, 37782 disk failures, 45153 power cuts, no violation |
| `tools/mutate.py` | 102 of 102 mutations caught |

In the interop scenarios cryptsetup opens and decrypts volumes made here, each program edits the
other's key slots, and header backups are byte-identical and interchangeable. Vector sources and
hashes are in `src/testdata/SOURCES.md`.

On macOS arm64 the tests (63 of 63, ReleaseSafe) and `cli_test.py` (31 of 31) pass; there was no
cryptsetup there to compare with. No volume made here has been mapped by a running
kernel's dm-crypt: cryptsetup decrypted the data itself, in user space. If the fuzzer reports that
it cannot delete or write a corpus file, give it a `--cache-dir` where it can.
