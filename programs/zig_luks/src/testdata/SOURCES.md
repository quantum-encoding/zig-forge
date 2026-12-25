# Test data

| file | what | origin |
|---|---|---|
| `xts.txt` | 240 NIST CAVP AES-XTS vectors (every tenth whole-block one, AES-128 and AES-256, both tweak formats) and 24 whole-block vectors from the IEEE 1619 section of OpenSSL's list, 12 of them 512-byte sectors | `tools/make_vectors.py` from the first two files below |
| `argon2.txt` | the version 0x13 test values of the Argon2 reference implementation with at most 64 MiB | `tools/make_vectors.py` from the third |
| `argon2id-aes256-4096.luks2.gz`, `pbkdf2-aes128-512.luks2.gz` | small volumes whose header, key slot and data were written by cryptsetup 2.8.9; passphrase `correct horse`, content the first 16384 bytes of `seq 1 100000` | `tools/make_fixtures.sh` |

| downloaded file | URL | sha256 |
|---|---|---|
| `XTSTestVectors.zip` (US Government work, public domain) | <https://csrc.nist.gov/CSRC/media/Projects/Cryptographic-Algorithm-Validation-Program/documents/aes/XTSTestVectors.zip> | `67bb04b018182f65530596786e7783f817d2e56509bf3b1f066609b8e3e29c36` |
| `evpciph_aes_common.txt` (OpenSSL 3.5.0, Apache-2.0) | <https://raw.githubusercontent.com/openssl/openssl/openssl-3.5.0/test/recipes/30-test_evp_data/evpciph_aes_common.txt> | `85d3a8d3ba83a12c8a58e5191d11cc2223e25a159e3d8129b84f4e96b6df7b9a` |
| `argon2-test.c` (phc-winner-argon2 20190702 `src/test.c`, CC0-1.0 or Apache-2.0) | <https://raw.githubusercontent.com/P-H-C/phc-winner-argon2/20190702/src/test.c> | `6a8eb32be02dcb8dc9651fd74e5bc2e0e3ce69cf11f7dc6cea78638aaffbeb05` |
| RFC 9106 (Argon2 tags quoted in `vectors_test.zig`) | <https://www.rfc-editor.org/rfc/rfc9106.txt> | `855c06f060379e34285e83a217e9069b5c72e161a1e54df9af5cd88dbb231f31` |
| RFC 7914 (PBKDF2-HMAC-SHA-256, same file) | <https://www.rfc-editor.org/rfc/rfc7914.txt> | `df55932f8b6a5d271f36a634d91a25903724e189ba6c120bf7257cd47f10b197` |
| RFC 6070 (PBKDF2-HMAC-SHA-1, same file) | <https://www.rfc-editor.org/rfc/rfc6070.txt> | `e8cb0810032ad90f0fbd2001e7a42a079b6551064225e12b2a1ad4a7cb9105ea` |

Fixtures as committed:

```
0b572069af7353af47f5d4f8b5bea0e608fe12bfa53bfe855e742eea740beb22  argon2id-aes256-4096.luks2.gz
9845bf5737335166df163e1e6cfba5b417ebb1a91a3daef8330fc5554ea8bc75  pbkdf2-aes128-512.luks2.gz
```
