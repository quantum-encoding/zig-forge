`cctv/`: the age test vectors of C2SP's CCTV, unchanged, 147 files.
Source: https://github.com/C2SP/CCTV, `age/testdata`, commit
b88c4b206254ac543df240097e0f1fcc6a664821. Licence: 0BSD, CC0 1.0 or Unlicense, as you choose.
`cctv.sha256` has the checksum of every file. The keys and passphrases in them are public
test values.

`hpke-pq-mlkem768x25519.json`: from https://github.com/FiloSottile/hpke, commit
8aa8a04dacd2fb6d7c40e16c3d57037d4eb5e659, `testdata/hpke-pq.json` (sha256
963d5c3130d42d150ab0c70379c37b025effe0fa16efc9a15a9b5600a4981c95, BSD-3-Clause): the entry with
kem_id 0x647a, kdf_id 1, aead_id 3, without its later encryptions and exports.

`spec-hybrid-key.txt`: the example key pair in the hybrid section of the age specification.

`age-1.4.0/`: made on 25 Dec 2026 by `tools/make-age-files.sh` with age 1.4.0 (commit
27282b6f4feedd127d810e21e119d1ca61fcbadb, built with Go 1.27.5), encrypted to the published test
keys in `../zig_ssh/testdata`.
