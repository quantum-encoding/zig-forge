# Where the vectors come from

`tools/make-vectors.py GNU_TAR OPENSSL RFC8032.txt` writes everything here, the same bytes each time,
except this file and the filesystem images. No part of zpkg takes part in making them.

| file | made by | source |
|---|---|---|
| `gnu.tar` | GNU tar 1.35, `--format=ustar --numeric-owner --owner=0 --group=0 --mtime=@0 -b1`; the manifest and its digests by CPython's `json` and `hashlib` | built from https://ftp.gnu.org/gnu/tar/tar-1.35.tar.xz, SHA-256 `4d62ff37342ec7aed748535323930c7cf94acf71c3591882b26a7ea50f3edc16`, release signature good against gnu-keyring.gpg |
| `hostile/*.tar` | CPython 3.15 `tarfile`, some headers patched afterwards with the checksum made right again | written for zpkg |
| `glob.txt` | CPython 3.15 `glob.translate`; three of the patterns are the examples of the TUF specification 1.0.37 | https://raw.githubusercontent.com/theupdateframework/specification/master/tuf-spec.md, SHA-256 `87c7136231b8cb3355736d8e7cfe88380d030cb2994ea283a19e78e03fb171ff` |
| `rfc8032.txt` | cut from section 7.1 of the RFC: name, secret key, public key, message, signature | https://www.rfc-editor.org/rfc/rfc8032.txt, SHA-256 `ed63657ff389301282b169b0abde9b5dd2c7e4d524fdfa5da6ff3094fc93c4c3` |
| `ext4.fs`, `ext2.fs`, `.txt` | e2fsprogs 1.47.4: `mke2fs -d`, `e2fsck -D`, block numbers by `debugfs`; digests by CPython (`tools/make-images.py`) | written for zpkg |
| `openssl-root.json` | signature by OpenSSL 4.1.1 `pkeyutl -sign -rawin`, canonical JSON by CPython; throwaway key, the SHA-256 of a public sentence | written for zpkg |

In the tests themselves: the precedence examples of https://semver.org/spec/v2.0.0.html (SHA-256
`f9d4b8b1a5e9a0de6621dbbc70d69fdf05310b7a737509317b94a7bddfb9409e`), and dates checked with GNU `date`.

Not in the repository, fetched and checked by `tools/tuf-conformance.sh`: tuf-conformance v2.5.0,
https://github.com/theupdateframework/tuf-conformance, SHA-256 of the archive
`e46f8a54119f6b1afe07dc078e0fe9224b94c70b5b7af9f0901c5cd50739af8f`.

Licences: the RFC's test vectors are Code Components under the Simplified BSD License of the IETF
Trust's Legal Provisions. The TUF specification is under the Community Specification License 1.0;
only three example patterns are used. The rest is
output made for zpkg.
